const std = @import("std");
const sf = @import("1_base/source_files.zig");
const diag = @import("1_base/diagnostic.zig");
const frontend = @import("0_commands/frontend_pipeline.zig");
const ModuleCache = frontend.cache.ModuleCache;

const Sample = struct {
    total: u64 = 0,
    tokenizing: u64 = 0,
    syntaxing: u64 = 0,
    module: u64 = 0,
    global: u64 = 0,
    safety: u64 = 0,
    hits: usize = 0,
    misses: usize = 0,
};

fn measure(io: std.Io, files: []const sf.SourceFile, session: ?*ModuleCache, edit: ?usize, revision: usize, jobs: usize) !Sample {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const inputs = try allocator.dupe(sf.SourceFile, files);
    if (edit) |index| inputs[index].code = try std.fmt.allocPrint(allocator, "{s}\n-- benchmark revision {d}\n", .{ inputs[index].code, revision });
    var diagnostics = try diag.Diagnostics.init(&allocator, inputs);
    defer diagnostics.deinit();
    var pipeline = frontend.FrontendPipeline.init(allocator, io, &diagnostics, .{
        .collect_stats = true,
        .module_jobs = jobs,
        .module_cache = session,
    });
    defer pipeline.deinit();
    const start = std.Io.Timestamp.now(io, .boot).nanoseconds;
    _ = pipeline.semantizeGlobalFiles(inputs) catch |err| {
        try diagnostics.dump();
        return err;
    };
    return .{
        .total = @intCast(std.Io.Timestamp.now(io, .boot).nanoseconds - start),
        .tokenizing = pipeline.tokenizing_ns,
        .syntaxing = pipeline.syntaxing_ns,
        .module = pipeline.module_semantizing_ns,
        .global = pipeline.global_semantic_ns,
        .safety = pipeline.safety_ns,
        .hits = pipeline.module_cache_hits,
        .misses = pipeline.module_cache_misses,
    };
}

fn milliseconds(ns: u64, iterations: usize) f64 {
    return @as(f64, @floatFromInt(ns)) / @as(f64, @floatFromInt(iterations)) / 1_000_000;
}

fn benchmark(io: std.Io, files: []const sf.SourceFile, name: []const u8, edit: ?usize, iterations: usize, reuse: bool, jobs: usize) !void {
    var session = ModuleCache.init(std.heap.page_allocator, .{});
    defer session.deinit();
    const cache = if (reuse) &session else null;
    // Prime both paths before timing to avoid mixing initial process/LLVM setup
    // with steady-state rebuilds. A cold session is reported separately.
    _ = try measure(io, files, cache, null, 0, jobs);
    var totals: Sample = .{};
    for (0..iterations) |index| {
        const sample = try measure(io, files, cache, edit, index, jobs);
        inline for (std.meta.fields(Sample)) |field| @field(totals, field.name) += @field(sample, field.name);
    }
    std.debug.print("{s},{s},{d:.3},{d:.3},{d:.3},{d:.3},{d:.3},{d:.3},{d},{d},{d:.2}\n", .{
        name,                                                            if (reuse) @as([]const u8, "reuse") else "clean",
        milliseconds(totals.total, iterations),                          milliseconds(totals.tokenizing, iterations),
        milliseconds(totals.syntaxing, iterations),                      milliseconds(totals.module, iterations),
        milliseconds(totals.global, iterations),                         milliseconds(totals.safety, iterations),
        totals.hits / iterations,                                        totals.misses / iterations,
        @as(f64, @floatFromInt(session.retained_bytes)) / (1024 * 1024),
    });
}

// Measure the shapes that a replacement call binder must handle. This
// samples inference before temporal body feedback and measures static rows.
const SafetyExperiment = enum { footprint, finite_graph };

fn measureSafety(io: std.Io, allocator: std.mem.Allocator, files: []const sf.SourceFile, jobs: usize, experiment: SafetyExperiment) !void {
    var diagnostics = try diag.Diagnostics.init(&allocator, files);
    defer diagnostics.deinit();
    var pipeline = frontend.FrontendPipeline.init(allocator, io, &diagnostics, .{ .module_jobs = jobs });
    defer pipeline.deinit();
    const start = std.Io.Timestamp.now(io, .boot).nanoseconds;
    const checked = if (pipeline.semantizeGlobalFiles(files)) |_| true else |err| blk: {
        try diagnostics.dump();
        if (err != error.Reported or pipeline.safety_ctx == null) return err;
        break :blk false;
    };
    const graph = &pipeline.global_graph.?;
    std.debug.print("baseline_checked={any}\nbaseline_frontend_us={d}\nbaseline_safety_us={d}\n", .{
        checked,
        @divTrunc(std.Io.Timestamp.now(io, .boot).nanoseconds - start, 1000),
        pipeline.safety_ns / 1000,
    });
    if (experiment == .finite_graph) return measureFiniteGraph(io, allocator, &pipeline);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var engine = @import("4_semantics/safety/summaries.zig").Engine.init(arena.allocator());
    defer engine.deinit();
    var inference = @import("4_semantics/safety/summary_infer.zig").Infer.init(arena.allocator(), graph, &engine);
    defer inference.deinit();
    inference.scratch_allocator = allocator;
    inference.unit = if (pipeline.global_unit) |*unit| unit else null;
    try inference.inferSafetySummariesFixedPoint();

    const Counts = struct {
        summaries: usize = 0,
        unknown_access: usize = 0,
        explicit_reference: usize = 0,
        root_input: usize = 0,
        projected_storage: usize = 0,
        through_reference: usize = 0,
        domain: usize = 0,
        dispatch_or_backing: usize = 0,
        global_access: usize = 0,
        guarded: usize = 0,
        post_states: usize = 0,
        opaque_effects: usize = 0,
    };
    const allocation_type = for (graph.functions.items) |function| {
        if (function.safety_primitive == .establish_allocation and function.output.len == 1)
            break graph.fields.items[function.output.start].ty;
    } else null;
    var counts: Counts = .{};
    var iterator = engine.summaries.iterator();
    while (iterator.next()) |row| {
        const function = graph.function(row.key_ptr.*);
        if (function.body == null or function.safety_primitive != .none) continue;
        const summary = row.value_ptr;
        const name = graph.text(graph.declaration(function.declaration).name);
        if (std.mem.eql(u8, name, "allocate") or std.mem.startsWith(u8, name, "allocate_") or
            std.mem.eql(u8, name, "_grow_dynamic_array") or std.mem.endsWith(u8, name, "$allocate"))
        {
            var writes: usize = 0;
            var indirect_or_backing: usize = 0;
            for (summary.input_accesses) |access| {
                writes += @intFromBool(access.mode == .write);
                indirect_or_backing += @intFromBool(access.backing or access.virtual_method != null or access.target.storage_domain != null);
            }
            std.debug.print("allocation_access_footprint function={s} function_id={d} unknown={} input_writes={d} indirect_or_backing={d} globals={d}\n", .{
                name, @intFromEnum(row.key_ptr.*), summary.unknown_access, writes, indirect_or_backing, summary.global_accesses.len,
            });
            if (function.output.len == 1 and summary.outputs.len == 1) {
                const output_type = graph.fields.items[function.output.start].ty;
                if (@import("4_semantics/global/types.zig").variants(graph, output_type)) |range| {
                    for (summary.outputs[0].variants) |outcome| {
                        if (outcome.index >= range.len) continue;
                        const variant = graph.variants.items[range.start + outcome.index];
                        const types = @import("4_semantics/global/types.zig");
                        const origins = if (allocation_type != null and variant.payload_type != null and
                            types.equal(graph, allocation_type.?, variant.payload_type.?))
                            backingAcquisitionOrigins(outcome.value)
                        else
                            null;
                        std.debug.print("allocation_outcome function_id={d} variant={s} cleanup_obligation={} fresh_roots={d} exact_fresh_backing={} backing_origins_present={} acquired_origins={d} forwarded_origins={d} backing_observes_fresh_owner={}\n", .{
                            @intFromEnum(row.key_ptr.*),
                            graph.text(variant.name),
                            outcome.value.fresh_cleanup_obligation,
                            outcome.value.fresh_owned_roots.len,
                            outcome.value.owns_fresh_backing,
                            origins != null,
                            if (origins) |value| value.fresh_acquisition_origins.len else 0,
                            if (origins) |value| value.input_acquisition_origins.len else 0,
                            if (origins) |value| value.observes_fresh_backing else false,
                        });
                    }
                }
            }
        }
        try reportCheckedReservationProducers(graph, function, &engine, allocator);
        counts.summaries += 1;
        counts.unknown_access += @intFromBool(summary.unknown_access);
        counts.global_access += summary.global_accesses.len;
        counts.guarded += summary.guarded_effects.len;
        counts.post_states += summary.input_post_states.len;
        counts.opaque_effects += summary.opaque_storage_effects.len;
        for (summary.input_accesses) |access| {
            const path = access.target.projections;
            if (access.backing or access.virtual_method != null or access.execution_output_path != null) {
                counts.dispatch_or_backing += 1;
            } else if (access.target.storage_domain != null) {
                counts.domain += 1;
            } else if (path.len == 0) {
                counts.root_input += 1;
            } else scan: {
                for (path, 0..) |projection, index| {
                    if (projection == .dereference) {
                        if (index + 1 == path.len) counts.explicit_reference += 1 else counts.through_reference += 1;
                        break :scan;
                    }
                }
                counts.projected_storage += 1;
            }
        }
    }
    inline for (std.meta.fields(Counts)) |field| {
        std.debug.print("{s}={d}\n", .{ field.name, @field(counts, field.name) });
    }
}

const SignatureShape = enum { builtin, scalar_reference, aggregate_reference, concurrent_reference, record, choice, virtual, other };

fn signatureShape(semantic: *const @import("4_semantics/global/graph.zig").GlobalSemanticGraph, id: @import("4_semantics/global/graph.zig").GlobalTypeId) SignatureShape {
    const types = @import("4_semantics/global/types.zig");
    return switch (semantic.semanticType(id)) {
        .builtin => .builtin,
        .virtual => .virtual,
        .pointer => |pointer| if (pointer.mutability == .concurrent)
            .concurrent_reference
        else if (semantic.semanticType(pointer.child) == .builtin)
            .scalar_reference
        else
            .aggregate_reference,
        else => if (types.variants(semantic, id) != null)
            .choice
        else if (types.fields(semantic, id) != null)
            .record
        else
            .other,
    };
}

fn reportCheckedReservationProducers(
    semantic: *const @import("4_semantics/global/graph.zig").GlobalSemanticGraph,
    function: @import("4_semantics/global/graph.zig").Function,
    engine: *const @import("4_semantics/safety/summaries.zig").Engine,
    allocator: std.mem.Allocator,
) !void {
    const inference = @import("4_semantics/safety/transformer_graph.zig");
    var nodes = try @import("4_semantics/global/reachability.zig").localBodyNodes(allocator, semantic, function.body orelse return);
    defer nodes.deinit();
    var iter = nodes.keyIterator();
    while (iter.next()) |id| {
        const operands = inference.checkedOperands(semantic, id.*) orelse continue;
        if (operands == .allocations) break;
    } else return;
    iter = nodes.keyIterator();
    while (iter.next()) |id| {
        const node = semantic.node(id.*).content;
        if (node != .switch_statement) continue;
        const selection = semantic.switches.items[@intFromEnum(node.switch_statement)];
        const scrutinee = semantic.node(selection.expression);
        const owner = inference.owningChoiceVariant(semantic, scrutinee.ty orelse continue) orelse continue;
        if (scrutinee.content != .binding_use) continue;
        const binding = semantic.binding(scrutinee.content.binding_use);
        const call = inference.resultCall(semantic, binding.initialization orelse continue) orelse continue;
        if (call.callee_value != null) continue;
        const summary = engine.summaries.get(call.callee) orelse continue;
        if (summary.outputs.len != 1) continue;
        const variants = @import("4_semantics/global/types.zig").variants(semantic, binding.ty) orelse continue;
        const producer = semantic.function(call.callee);
        if (producer.body) |producer_body| {
            var producer_nodes = try @import("4_semantics/global/reachability.zig").localBodyNodes(allocator, semantic, producer_body);
            defer producer_nodes.deinit();
            var evaluated = producer_nodes.keyIterator();
            while (evaluated.next()) |producer_node| {
                const dispatch = semantic.node(producer_node.*).content;
                if (dispatch != .virtual_call) continue;
                const method = semantic.virtual_calls.items[@intFromEnum(dispatch.virtual_call)];
                const registry = semantic.virtual_registries.items[@intFromEnum(method.safety_methods)];
                const contract = registry.safety_contract;
                std.debug.print("reservation_provider_dispatch producer={s} method={s} bounded_access={}\n", .{
                    semantic.text(semantic.declaration(producer.declaration).name),
                    semantic.text(method.method_name),
                    if (contract) |spec| spec.bounded_access else false,
                });
            }
        }
        var owning = false;
        var plain = false;
        for (summary.outputs[0].variants) |variant| {
            const value = variant.value;
            if (variants.start + variant.index == @intFromEnum(owner)) {
                owning = value.owns_fresh_backing and value.fresh_owned_roots.len == 1;
            } else if (variant.index < variants.len) {
                plain = value.fresh_owned_roots.len == 0 and !value.fresh_cleanup_obligation;
            }
            var transfers: usize = 0;
            for (value.input_dependencies) |dependency| transfers += @intFromBool(dependency.transfers_ownership);
            std.debug.print("reservation_match_producer caller={s} producer={s} owning_variant={} owns_backing={} owns_roots={d} input_ownership_transfers={d} unknown_access={} input_accesses={d}\n", .{
                semantic.text(semantic.declaration(function.declaration).name),
                semantic.text(semantic.declaration(semantic.function(call.callee).declaration).name),
                variants.start + variant.index == @intFromEnum(owner),
                value.owns_fresh_backing,
                value.fresh_owned_roots.len,
                transfers,
                summary.unknown_access,
                summary.input_accesses.len,
            });
        }
        if (!summary.unknown_access and summary.global_accesses.len == 0 and owning and plain) {
            for (summary.input_accesses) |access| {
                if (access.mode != .read or access.backing or access.virtual_method != null or
                    access.target.storage_domain != null or access.execution_output_path != null) break;
            } else {
                try measureReadOnlyProducerProjection(semantic.text(semantic.declaration(producer.declaration).name), summary.input_accesses.len, @intFromEnum(owner) == variants.start, allocator);
            }
        }
    }
}

fn measureReadOnlyProducerProjection(
    name: []const u8,
    read_count: usize,
    owner_first: bool,
    allocator: std.mem.Allocator,
) !void {
    var context: SafetyDecision.Context = .{ .allocator = allocator };
    defer context.deinit();
    var workspace = std.heap.ArenaAllocator.init(allocator);
    defer workspace.deinit();
    const arena = workspace.allocator();
    const outputs = try abstractOwningReturn(@enumFromInt(0), @enumFromInt(1), @enumFromInt(2), owner_first, &context, arena);
    var permission: SafetyDecision.Formula = .yes;
    var admitted: SafetyDecision.Formula = .yes;
    for (3..3 + read_count) |index| {
        const slot = @as(@import("4_semantics/safety/guarded_transformer.zig").Slot, @enumFromInt(index));
        permission = try context.select(try context.variable(slot), permission, .no);
        admitted = try context.select(try context.variable(SafetyDecision.Relation.coordinate(slot, .input)), admitted, .no);
    }
    const accesses = try SafetyProduct.fromTransformer(.{
        .returns = permission,
        .violates = try context.select(permission, .no, .yes),
    }, &context, arena);
    const producer = try accesses.then(outputs, &context, arena);
    const tag = try context.variable(SafetyDecision.Relation.coordinate(@enumFromInt(0), .input));
    const occupied = try context.variable(SafetyDecision.Relation.coordinate(@enumFromInt(2), .input));
    const selected_owner = if (owner_first) try context.select(tag, .no, .yes) else tag;
    const selected_error = try context.select(selected_owner, .no, .yes);
    const success = try producer.selectOutcome(selected_owner, &context, arena);
    const failure = try producer.selectOutcome(selected_error, &context, arena);
    const rejected = try context.select(admitted, .no, .yes);
    if (try success.returnDomain(&context) != admitted or try failure.returnDomain(&context) != admitted or
        success.violates != rejected or failure.violates != rejected or
        !try success.establishes(admitted, occupied, &context) or
        !try failure.establishes(admitted, try context.select(occupied, .no, .yes), &context))
        return error.CompiledReservationMismatch;
    std.debug.print("reservation_producer_output_projection producer={s} owning_and_error_outcomes_correlated=true entry_read_obligations={d}\n", .{ name, read_count });
}

fn measureFiniteGraph(io: std.Io, allocator: std.mem.Allocator, pipeline: *const frontend.FrontendPipeline) !void {
    const graph_mod = @import("4_semantics/global/graph.zig");
    const Flow = @import("4_semantics/safety/structured_flow.zig").Flow;
    const finite = @import("4_semantics/safety/finite_graph.zig");
    const Slots = @import("4_semantics/safety/finite_slots.zig").Slots;
    const TracedResolver = struct {
        inner: finite.Resolver,
        unsupported: *?Flow.Block.Action,

        pub fn resolve(self: @This(), block: usize, action: Flow.Block.Action, edge: Flow.Edge) !Flow.ResolvedEdge {
            return self.inner.resolve(block, action, edge) catch |err| {
                self.unsupported.* = action;
                return err;
            };
        }
    };
    const semantic = &pipeline.global_graph.?;
    var counts: struct {
        bodies: usize = 0,
        unsupported_signature: usize = 0,
        unsupported_frame: usize = 0,
        unsupported_action: usize = 0,
        unresolved_storage: usize = 0,
        unproved_callee: usize = 0,
        accepted: usize = 0,
        rejected: usize = 0,
    } = .{};
    const shape_count = std.meta.fields(SignatureShape).len;
    var unsupported_shapes: [2][shape_count]usize = @splat(@splat(0));
    const start = std.Io.Clock.awake.now(io);
    var pending = try std.DynamicBitSetUnmanaged.initEmpty(allocator, semantic.functions.items.len);
    defer pending.deinit(allocator);
    var proofs: finite.VerifiedCalls = .empty;
    defer {
        var values = proofs.valueIterator();
        while (values.next()) |proof| allocator.free(proof.outcome_masks);
        proofs.deinit(allocator);
    }
    const decision_graph = @import("4_semantics/safety/transformer_graph.zig");
    var outcome_frames = std.heap.ArenaAllocator.init(allocator);
    defer outcome_frames.deinit();
    var outcome_group: std.ArrayList(decision_graph.GroupMember) = .empty;
    defer outcome_group.deinit(allocator);
    const standard_contracts = @import("4_semantics/global/standard_contracts.zig");
    var owned_types: std.ArrayList(graph_mod.GlobalTypeId) = .empty;
    defer owned_types.deinit(allocator);
    for (semantic.functions.items, 0..) |function, index| {
        const id: graph_mod.GlobalFunctionId = @enumFromInt(index);
        if (pipeline.global_unit) |unit| if (!unit.contains(id)) continue;
        if (!function.flags.is_deinit) continue;
        if (standard_contracts.deinitializedType(semantic, id)) |ty| try owned_types.append(allocator, ty);
    }
    const Primitive = @TypeOf(semantic.functions.items[0].safety_primitive);
    var reachable_primitives: std.EnumArray(Primitive, usize) = .initFill(0);
    var indexed_inputs: std.AutoHashMapUnmanaged(graph_mod.GlobalFunctionId, IndexedInput) = .empty;
    defer indexed_inputs.deinit(allocator);
    for (semantic.functions.items, 0..) |function, index| {
        const id: graph_mod.GlobalFunctionId = @enumFromInt(index);
        if (pipeline.global_unit) |unit| if (!unit.contains(id)) continue;
        if (function.safety_primitive != .none) {
            reachable_primitives.getPtr(function.safety_primitive).* += 1;
            continue;
        }
        if (function.body == null) continue;
        try measureOwningChoiceTransfers(semantic, function, allocator);
        try measureProjectedLifecycle(semantic, id, function, allocator);
        try measureCheckedReservation(semantic, function, allocator);
        try measureOpaqueRelocation(io, semantic, function, allocator);
        try measureDecisionCustody(semantic, function, owned_types.items, allocator);
        try measureUnsignedFieldForwarding(semantic, function, allocator);
        {
            var context: SafetyDecision.Context = .{ .allocator = allocator };
            defer context.deinit();
            var workspace = std.heap.ArenaAllocator.init(allocator);
            defer workspace.deinit();
            if (try measureEstablishedSlotIndex(semantic, function, &context, workspace.allocator())) |entry|
                try indexed_inputs.put(allocator, id, .{ .argument = entry.argument, .field = entry.field });
        }
        try measureDecisionOutcomes(semantic, id, function, allocator, &outcome_group, outcome_frames.allocator());
        pending.set(index);
        counts.bodies += 1;
    }
    if (indexed_inputs.count() != 0) {
        for (semantic.functions.items, 0..) |function, index| {
            if (pipeline.global_unit) |unit| if (!unit.contains(@enumFromInt(index))) continue;
            try measureForwardedSlotCalls(semantic, function, indexed_inputs, allocator);
        }
    }
    try measureDecisionOutcomeGroup(io, semantic, allocator, outcome_group.items);
    while (pending.count() != 0) {
        const previous = proofs.count();
        for (semantic.functions.items, 0..) |function, index| {
            if (!pending.isSet(index)) continue;
            pending.unset(index);
            const id: graph_mod.GlobalFunctionId = @enumFromInt(index);
            const body = function.body.?;
            var arena = std.heap.ArenaAllocator.init(allocator);
            defer arena.deinit();
            const transient = arena.allocator();
            try measureObservationCalls(semantic, body, transient);
            const flow = try Flow.lower(transient, semantic, body);
            var frame = finite.LexicalFrame.buildFunction(transient, semantic, flow, function) catch |err| switch (err) {
                error.UnsupportedFiniteSignature => {
                    for ([_]@TypeOf(function.input_bindings){ function.input_bindings, function.output_bindings }, &unsupported_shapes) |range, *shapes| {
                        for (semantic.binding_refs.items[range.start..][0..range.len]) |binding| {
                            const shape = signatureShape(semantic, semantic.binding(binding).ty);
                            shapes[@intFromEnum(shape)] += 1;
                        }
                    }
                    counts.unsupported_signature += 1;
                    continue;
                },
                error.UnsupportedFiniteGraphAction => {
                    counts.unsupported_frame += 1;
                    continue;
                },
                else => return err,
            };
            frame.resolver.verified = &proofs;
            const headers = try transient.alloc(?Slots, flow.blocks.len);
            @memset(headers, null);
            const initial = try frame.entry(transient);
            var unsupported: ?Flow.Block.Action = null;
            const resolver: TracedResolver = .{ .inner = frame.resolver, .unsupported = &unsupported };
            flow.solveSlots(transient, headers, initial, resolver, null, .{}) catch |err| {
                if (err == error.UnprovedFiniteCallee) {
                    pending.set(index);
                    continue;
                }
                if (unsupported) |action| {
                    const node: ?graph_mod.GlobalNodeId = switch (action) {
                        .statement => |statement| statement,
                        .condition => |condition| condition.expression,
                        else => null,
                    };
                    const shape = if (node) |value| @tagName(semantic.node(value).content) else @tagName(action);
                    std.debug.print("finite_graph_unsupported function={d} action={s} error={s}\n", .{ index, shape, @errorName(err) });
                }
                switch (err) {
                    error.UnsupportedFiniteGraphAction => counts.unsupported_action += 1,
                    error.UnresolvedFiniteGraphReference => counts.unresolved_storage += 1,
                    error.UnprovedObservation, error.UnprovedAuthority => counts.rejected += 1,
                    else => return err,
                }
                continue;
            };
            frame.checkOutputs(flow, headers) catch {
                counts.rejected += 1;
                continue;
            };
            const proof = try finite.CallProof.fromHeaders(allocator, frame, flow, headers);
            errdefer allocator.free(proof.outcome_masks);
            try proofs.put(allocator, id, proof);
            counts.accepted += 1;
        }
        if (proofs.count() == previous) break;
    }
    counts.unproved_callee = pending.count();
    inline for (std.meta.fields(@TypeOf(counts))) |field| {
        std.debug.print("{s}={d}\n", .{ field.name, @field(counts, field.name) });
    }
    for ([_][]const u8{ "input", "output" }, unsupported_shapes) |direction, shapes| {
        for (std.enums.values(SignatureShape), shapes) |shape, count| {
            if (count != 0) std.debug.print("bindings_in_unsupported_signatures_{s}_{s}={d}\n", .{ direction, @tagName(shape), count });
        }
    }
    for (std.enums.values(Primitive)) |primitive| {
        const count = reachable_primitives.get(primitive);
        if (count != 0) std.debug.print("reachable_primitive_{s}={d}\n", .{ @tagName(primitive), count });
    }
    std.debug.print("finite_graph_us={d}\n", .{@divTrunc(start.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds(), 1000)});
}

// Compare the actual transfer fragment against its incoming and outgoing
// occupancy invariant. The scrutinee is supplied at the call boundary.
fn measureOwningChoiceTransfers(semantic: *const @import("4_semantics/global/graph.zig").GlobalSemanticGraph, function: @import("4_semantics/global/graph.zig").Function, allocator: std.mem.Allocator) !void {
    const inference = @import("4_semantics/safety/transformer_graph.zig");
    const Slot = @import("4_semantics/safety/guarded_transformer.zig").Slot;
    if (function.output_bindings.len != 1) return;
    const output = semantic.binding_refs.items[function.output_bindings.start];
    const ty = semantic.binding(output).ty;
    const owner = inference.owningChoiceVariant(semantic, ty) orelse return;
    const body_id = function.body orelse return;
    const body = semantic.blocks.items[@intFromEnum(body_id)];
    const statements = semantic.node_refs.items[body.nodes.start..][0..body.nodes.len];
    if (statements.len != 0) try measureOwningEarlyReturn(semantic, function, body_id, statements[0], output, owner, allocator);
    for (statements) |statement| {
        const node = semantic.node(statement).content;
        const source = switch (node) {
            .switch_statement => |id| blk: {
                const selection = semantic.switches.items[@intFromEnum(id)];
                if (!selection.exhaustive or selection.cases.len != 2 or selection.default_block != null) continue;
                break :blk selection.expression;
            },
            .assignment => |assignment| blk: {
                if (assignment.binding != output) continue;
                const move = semantic.node(assignment.value).content;
                if (move != .move_value) continue;
                break :blk move.move_value;
            },
            else => continue,
        };
        const scrutinee = semantic.node(source).content;
        if (scrutinee != .binding_use or scrutinee.binding_use == output) continue;
        if (!@import("4_semantics/global/types.zig").equal(semantic, ty, semantic.binding(scrutinee.binding_use).ty)) continue;

        var context: SafetyDecision.Context = .{ .allocator = allocator };
        defer context.deinit();
        var workspace = std.heap.ArenaAllocator.init(allocator);
        defer workspace.deinit();
        const arena = workspace.allocator();
        const slots: []const Slot = &.{ @enumFromInt(0), @enumFromInt(1), @enumFromInt(2), @enumFromInt(3), @enumFromInt(4), @enumFromInt(5) };
        const inferred = (inference.inferStatementSequence(semantic, body_id, &.{statement}, &.{ scrutinee.binding_use, output }, &.{}, .{
            .extra_slots = 4,
            .choice_payloads = &.{
                .{ .binding = scrutinee.binding_use, .variant = owner, .initialized = slots[2], .occupied = slots[3] },
                .{ .binding = output, .variant = owner, .initialized = slots[4], .occupied = slots[5] },
            },
        }, &context, arena) catch |err| switch (err) {
            error.UnsupportedTransformerNode, error.UnresolvedReferenceTarget, error.MissingCallTransformer, error.MissingCoordinate => continue,
            else => return err,
        }) orelse continue;
        const variant_range = @import("4_semantics/global/types.zig").variants(semantic, ty).?;
        const owner_is_first = @intFromEnum(owner) == variant_range.start;
        const input_tag = try context.variable(SafetyDecision.Relation.coordinate(slots[0], .input));
        const input_tag_owns = if (owner_is_first) try context.select(input_tag, .no, .yes) else input_tag;
        const output_tag = try context.variable(SafetyDecision.Relation.coordinate(slots[1], .input));
        const output_tag_owns = if (owner_is_first) try context.select(output_tag, .no, .yes) else output_tag;
        const input_initialized = try context.variable(SafetyDecision.Relation.coordinate(slots[2], .input));
        const input_occupied = try context.variable(SafetyDecision.Relation.coordinate(slots[3], .input));
        const output_initialized = try context.variable(SafetyDecision.Relation.coordinate(slots[4], .input));
        const output_occupied = try context.variable(SafetyDecision.Relation.coordinate(slots[5], .input));
        const admitted = try context.select(input_initialized, try context.select(output_occupied, .no, .yes), .no);
        const returned = try inferred.effect.returnDomain(&context);
        const input_empty = try context.select(input_occupied, .no, .yes);
        const consumed = try context.select(input_initialized, .no, input_empty);
        const published = try context.select(output_initialized, consumed, .no);
        for ([_]bool{ false, true }) |owns| {
            const input_variant = if (owns) input_tag_owns else try context.select(input_tag_owns, .no, .yes);
            const input_payload = if (owns) input_occupied else input_empty;
            const incoming = try context.select(input_variant, input_payload, .no);
            const pre = try context.select(admitted, incoming, .no);
            const output_variant = if (owns) output_tag_owns else try context.select(output_tag_owns, .no, .yes);
            const output_payload = if (owns) output_occupied else try context.select(output_occupied, .no, .yes);
            const outgoing = try context.select(output_variant, output_payload, .no);
            const post = try context.select(published, outgoing, .no);
            if (try context.select(returned, .no, pre) != .no or !try inferred.effect.establishes(pre, post, &context)) break;
        } else {
            if (node == .assignment) {
                std.debug.print("compiled_owning_move function={s} tag_and_custody_transferred=true\n", .{
                    semantic.text(semantic.declaration(function.declaration).name),
                });
                continue;
            }
            std.debug.print("compiled_owning_match function={s} success_and_error_repacked=true\n", .{
                semantic.text(semantic.declaration(function.declaration).name),
            });
            const initializer = semantic.binding(scrutinee.binding_use).initialization orelse continue;
            const call_node = switch (semantic.node(initializer).content) {
                .struct_field_access => |field| if (field.field_index == 0) field.value else continue,
                .function_call => initializer,
                else => continue,
            };
            const call = semantic.node(call_node).content;
            if (call != .function_call or call.function_call.callee_value != null) continue;
            // Compare the compiled continuation with direct forwarding
            // under the same abstract producer. The producer's tag and
            // custody are correlated, with both outcomes admitted.
            const produce = try abstractOwningReturn(slots[0], slots[2], slots[3], owner_is_first, &context, arena);
            const forwarded = try abstractOwningReturn(slots[1], slots[4], slots[5], owner_is_first, &context, arena);
            const repacked = try produce.then(inferred.effect, &context, arena);
            const projection: []const ?Slot = &.{ null, slots[0], null, null, slots[1], slots[2] };
            const vacant = try context.select(try context.variable(slots[5]), .no, .yes);
            const admission = try SafetyProduct.fromTransformer(.{
                .returns = vacant,
                .violates = try context.select(vacant, .no, .yes),
            }, &context, arena);
            const direct = try admission.then(forwarded, &context, arena);
            const call_frame = try repacked.projectCoordinates(projection, &context, arena);
            const direct_frame = try direct.projectCoordinates(projection, &context, arena);
            if (!try call_frame.covers(direct_frame, &context) or !try direct_frame.covers(call_frame, &context)) continue;
            std.debug.print("compiled_owning_match_forwarding producer={s} abstract_producer=true equivalent_returns=true occupied_output_rejected=true\n", .{
                semantic.text(semantic.declaration(semantic.function(call.function_call.callee).declaration).name),
            });
        }
    }
}

// Check a zero guard using the compiled comparison and return statements,
// including the normal continuation when the guard is false.
fn measureOwningEarlyReturn(
    semantic: *const @import("4_semantics/global/graph.zig").GlobalSemanticGraph,
    function: @import("4_semantics/global/graph.zig").Function,
    body: @import("4_semantics/global/graph.zig").GlobalBlockId,
    statement: @import("4_semantics/global/graph.zig").GlobalNodeId,
    output: @import("4_semantics/global/graph.zig").GlobalBindingId,
    owner: @import("4_semantics/global/graph.zig").GlobalVariantId,
    allocator: std.mem.Allocator,
) !void {
    const types = @import("4_semantics/global/types.zig");
    const inference = @import("4_semantics/safety/transformer_graph.zig");
    const branch = semantic.node(statement).content;
    if (branch != .if_statement or branch.if_statement.else_block != null) return;
    const comparison = semantic.node(branch.if_statement.condition).content;
    if (comparison != .comparison or comparison.comparison.operator != .equal) return;
    const left = semantic.node(comparison.comparison.left).content;
    const right = semantic.node(comparison.comparison.right).content;
    if (left != .binding_use or right != .int_literal or right.int_literal != 0) return;
    const count = left.binding_use;
    const count_type = semantic.binding(count).ty;
    if (!types.isBuiltin(semantic, count_type, .UIntNative)) return;
    const arm = semantic.blocks.items[@intFromEnum(branch.if_statement.then_block)];
    if (arm.nodes.len == 0) return;
    if (semantic.node(semantic.node_refs.items[arm.nodes.start + arm.nodes.len - 1]).content != .return_statement) return;

    var workspace = std.heap.ArenaAllocator.init(allocator);
    defer workspace.deinit();
    const arena = workspace.allocator();
    var context: SafetyDecision.Context = .{ .allocator = allocator };
    defer context.deinit();
    var exits: inference.ExitProducts = .{};
    const proof = (inference.inferStatementExits(semantic, body, &.{statement}, &.{ count, output }, &.{}, .{
        .extra_slots = 2,
        .unsigned_cells = &.{.{ .binding = count }},
        .choice_payloads = &.{.{ .binding = output, .variant = owner, .initialized = @enumFromInt(2), .occupied = @enumFromInt(3) }},
    }, &context, arena, &exits) catch |err| switch (err) {
        error.UnsupportedTransformerNode, error.MissingCoordinate, error.MissingCallTransformer => return,
        else => return err,
    }) orelse return;
    const tag = try context.variable(SafetyDecision.Relation.coordinate(@enumFromInt(1), .input));
    const initialized = try context.variable(SafetyDecision.Relation.coordinate(@enumFromInt(2), .input));
    const occupied = try context.variable(SafetyDecision.Relation.coordinate(@enumFromInt(3), .input));
    const vacant = try context.select(occupied, .no, .yes);
    var zero: SafetyDecision.Formula = .yes;
    for (4..proof.width) |index| {
        const bit = try context.variable(SafetyDecision.Relation.coordinate(@enumFromInt(index), .input));
        zero = try context.select(bit, .no, zero);
    }
    const pre = try context.select(zero, vacant, .no);
    const variants = types.variants(semantic, semantic.binding(output).ty).?;
    const error_tag = if (@intFromEnum(owner) == variants.start) tag else try context.select(tag, .no, .yes);
    const post = try context.select(error_tag, try context.select(initialized, vacant, .no), .no);
    const early = exits.returned orelse return;
    const continued = exits.fallthrough orelse return;
    const returned = try early.returnDomain(&context);
    if (try context.select(returned, .no, pre) != .no or !try early.establishes(pre, post, &context)) return;

    const nonzero = try context.select(zero, .no, .yes);
    if (continued.violates != .no or try continued.returnDomain(&context) != nonzero) return;
    for (0..proof.width) |index| {
        if (!try continued.preservesCell(@enumFromInt(index), &context)) return;
    }
    std.debug.print("compiled_owning_early_return function={s} zero_returns_error=true nonzero_preserves_frame=true\n", .{
        semantic.text(semantic.declaration(function.declaration).name),
    });
}

fn abstractOwningReturn(tag: @import("4_semantics/safety/guarded_transformer.zig").Slot, initialized: @TypeOf(tag), occupied: @TypeOf(tag), owner_is_first: bool, context: *SafetyDecision.Context, arena: std.mem.Allocator) !SafetyProduct {
    const non_owner_tag: SafetyDecision.Formula = if (owner_is_first) .yes else .no;
    const owner_tag: SafetyDecision.Formula = if (owner_is_first) .no else .yes;
    const owner = try SafetyProduct.fromTransformer(.{ .writes = &.{
        .{ .slot = tag, .value = owner_tag },
        .{ .slot = initialized, .value = .yes },
        .{ .slot = occupied, .value = .yes },
    } }, context, arena);
    const empty = try SafetyProduct.fromTransformer(.{ .writes = &.{
        .{ .slot = tag, .value = non_owner_tag },
        .{ .slot = initialized, .value = .yes },
        .{ .slot = occupied, .value = .no },
    } }, context, arena);
    return owner.join(empty, context, arena);
}

// Compare the observation projection only. The benchmark keeps the
// baseline diagnostic and the finite graph verdict separate.
fn measureDecisionOutcomeGroup(
    io: std.Io,
    semantic: *const @import("4_semantics/global/graph.zig").GlobalSemanticGraph,
    allocator: std.mem.Allocator,
    members: []const @import("4_semantics/safety/transformer_graph.zig").GroupMember,
) !void {
    if (members.len == 0) return;
    const decision = @import("4_semantics/safety/decision_transformer.zig");
    const inference = @import("4_semantics/safety/transformer_graph.zig");
    var allocated_bytes: u64 = 0;
    var counter: @import("1_base/profile.zig").AllocationCounter = .{
        .child = allocator,
        .requested_bytes = &allocated_bytes,
    };
    const measured = counter.allocator();
    var context: decision.Context = .{ .allocator = measured };
    defer context.deinit();
    var workspace = std.heap.ArenaAllocator.init(measured);
    defer workspace.deinit();
    const arena = workspace.allocator();
    const products = try arena.alloc(SafetyProduct, members.len);
    const started = std.Io.Clock.awake.now(io);
    inference.inferProductGroup(semantic, &.{}, members, products, &context, arena, .{}) catch |err| switch (err) {
        error.UnsupportedTransformerNode, error.MissingCallTransformer, error.UnresolvedReferenceTarget, error.MissingVirtualReceiver => {
            std.debug.print("decision_outcome_group unsupported={s}\n", .{@errorName(err)});
            return;
        },
        else => return err,
    };
    std.debug.print("decision_outcome_inference members={d} elapsed_us={d} allocated_bytes={d} interned_nodes={d}\n", .{
        members.len,
        @divTrunc(started.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds(), 1000),
        allocated_bytes,
        context.nodes.count(),
    });
    for (members, products) |member, product| {
        const function = semantic.function(member.function);
        const name = semantic.text(semantic.declaration(function.declaration).name);
        const cells = member.publishedWidth(semantic, &.{});
        const slots = try arena.alloc(@import("4_semantics/safety/guarded_transformer.zig").Slot, cells);
        for (slots, 0..) |*slot, i| slot.* = @enumFromInt(i);
        const relation = try product.materialize(slots, &context, arena);
        var reads_old_output = false;
        for (member.formals.?.len - 1..member.resultEnd(semantic, &.{})) |slot| {
            reads_old_output = reads_old_output or try relation.readsEntry(@enumFromInt(slot), &context, allocator);
        }
        std.debug.print("decision_outcome_group function={s} possible_violation={} reads_old_output={} retained_decision_nodes={d}\n", .{
            name, relation.violates != .no, reads_old_output, try relation.reachableNodeCount(&context, allocator),
        });
        printDecisionRows(relation, &context, name, cells);
    }
}

// Diagnostic for the registered Allocation layout. Seeing an origin in
// this projection does not prove that it is the only possible origin.
fn backingAcquisitionOrigins(value: *const @import("4_semantics/safety/facts.zig").ValueEffect) ?*const @import("4_semantics/safety/facts.zig").ValueEffect {
    const field = @import("4_semantics/primitives/registry.zig").AllocationTransfer.backing_reference_field;
    for (value.fields) |backing| {
        if (backing.index != field) continue;
        for (backing.value.variants) |variant| {
            if (variant.index != 1) continue;
            for (variant.value.fields) |payload| {
                if (payload.index == 0) return payload.value;
            }
        }
    }
    return null;
}

const SafetyProduct = @import("4_semantics/safety/relation_product.zig").Product;
const SafetyDecision = @import("4_semantics/safety/decision_transformer.zig");
const IndexedInput = struct { argument: usize, field: u32, contract: ?SafetyProduct = null };

fn measureForwardedSlotCalls(
    semantic: *const @import("4_semantics/global/graph.zig").GlobalSemanticGraph,
    function: @import("4_semantics/global/graph.zig").Function,
    indexed: std.AutoHashMapUnmanaged(@import("4_semantics/global/graph.zig").GlobalFunctionId, IndexedInput),
    allocator: std.mem.Allocator,
) !void {
    const forwarding = @import("4_semantics/safety/lexical_forwarding.zig");
    const body_id = function.body orelse return;
    const body = semantic.blocks.items[@intFromEnum(body_id)];
    for (semantic.node_refs.items[body.nodes.start..][0..body.nodes.len]) |id| {
        const node = semantic.node(id).content;
        if (node != .function_call or node.function_call.callee_value != null) continue;
        const projection = indexed.get(node.function_call.callee) orelse continue;
        const input = semantic.node(node.function_call.input).content;
        if (input != .struct_value_literal or input.struct_value_literal.assumed_fields.len != 0 or projection.argument >= input.struct_value_literal.fields.len) continue;
        const formal = semantic.function(node.function_call.callee).input_bindings;
        const binding = semantic.binding_refs.items[formal.start + projection.argument];
        const name = semantic.text(semantic.binding(binding).name);
        const fields = input.struct_value_literal.fields;
        for (semantic.value_fields.items[fields.start..][0..fields.len]) |actual| {
            if (!std.mem.eql(u8, semantic.text(actual.name), name)) continue;
            const origin = (try forwarding.forwardedUnsignedArgument(allocator, semantic, body_id, id, actual.value, projection.field)) orelse break;
            const owner = semantic.text(semantic.declaration(function.declaration).name);
            const expression = semantic.node(origin).content;
            const label = if (expression == .binding_use) semantic.text(semantic.binding(expression.binding_use).name) else @tagName(expression);
            std.debug.print("forwarded_slot_index function={s} source={s}\n", .{ owner, label });
            for (semantic.value_fields.items[fields.start..][0..fields.len]) |argument| {
                if (!std.mem.eql(u8, semantic.text(argument.name), "allocation")) continue;
                const projected = @import("4_semantics/safety/transformer_graph.zig").borrowedField(semantic, argument.value) orelse continue;
                std.debug.print("forwarded_slot_backing function={s} base={s} field={d}\n", .{
                    owner, semantic.text(semantic.binding(projected.binding).name), projected.field,
                });
            }
            break;
        }
    }
}

fn measureEstablishedSlotIndex(
    semantic: *const @import("4_semantics/global/graph.zig").GlobalSemanticGraph,
    function: @import("4_semantics/global/graph.zig").Function,
    context: *SafetyDecision.Context,
    arena: std.mem.Allocator,
) !?IndexedInput {
    const inference = @import("4_semantics/safety/transformer_graph.zig");
    const body = semantic.blocks.items[@intFromEnum(function.body orelse return null)];
    for (semantic.node_refs.items[body.nodes.start..][0..body.nodes.len]) |id| {
        const node = semantic.node(id).content;
        if (node != .function_call or node.function_call.callee_value != null or
            semantic.function(node.function_call.callee).safety_primitive != .trusted_opaque_move_in) continue;
        const input = semantic.node(node.function_call.input).content;
        if (input != .struct_value_literal or input.struct_value_literal.fields.len != 3) continue;
        const args = semantic.value_fields.items[input.struct_value_literal.fields.start..][0..3];
        const allocation = semantic.node(args[0].value).content;
        if (allocation != .binding_use) continue;
        const slot = inference.establishedSlot(semantic, function.body.?, id, args[1].value, allocation.binding_use) orelse continue;
        const name = semantic.text(semantic.declaration(function.declaration).name);
        std.debug.print("established_slot_index function={s} expression={s} uninterrupted={}\n", .{ name, @tagName(semantic.node(slot.index).content), slot.uninterrupted });
        const field = semantic.node(slot.index).content;
        if (field != .struct_field_access) continue;
        const origin = semantic.node(field.struct_field_access.value).content;
        if (origin != .binding_use) continue;
        const formals = function.input_bindings;
        const ordinal = std.mem.indexOfScalar(@TypeOf(origin.binding_use), semantic.binding_refs.items[formals.start..][0..formals.len], origin.binding_use) orelse continue;
        var contract: ?SafetyProduct = null;
        const move = semantic.node(args[2].value).content;
        if (move == .move_value) {
            const owner = semantic.node(move.move_value).content;
            if (owner == .binding_use) contract = try measureIndexedTransfer(semantic, function, id, allocation.binding_use, owner.binding_use, origin.binding_use, field.struct_field_access.field_index, slot.index, context, arena);
        }
        return .{ .argument = ordinal, .field = field.struct_field_access.field_index, .contract = contract };
    }
    return null;
}

fn measureIndexedTransfer(
    semantic: *const @import("4_semantics/global/graph.zig").GlobalSemanticGraph,
    function: @import("4_semantics/global/graph.zig").Function,
    call: @import("4_semantics/global/graph.zig").GlobalNodeId,
    allocation: @import("4_semantics/global/graph.zig").GlobalBindingId,
    source: @import("4_semantics/global/graph.zig").GlobalBindingId,
    record: @import("4_semantics/global/graph.zig").GlobalBindingId,
    field: u32,
    index: @import("4_semantics/global/graph.zig").GlobalNodeId,
    context: *SafetyDecision.Context,
    arena: std.mem.Allocator,
) !?SafetyProduct {
    const inference = @import("4_semantics/safety/transformer_graph.zig");
    const decision = @import("4_semantics/safety/decision_transformer.zig");
    const inferred = (inference.inferCallEffect(semantic, function.body.?, call, &.{ source, record }, &.{}, .{
        .extra_slots = 4,
        .custody = &.{source},
        .observed_backings = &.{.{ .binding = allocation, .live = @enumFromInt(2) }},
        .unsigned_cells = &.{.{ .binding = record, .field = field }},
        .opaque_retention = &.{.{
            .anchor = allocation,
            .source = source,
            .dependencies = &.{},
            .index = .{ .queried = index, .resident = @enumFromInt(3), .write = @enumFromInt(4), .other_vacant = @enumFromInt(5) },
        }},
    }, context, arena) catch |err| switch (err) {
        error.UnsupportedTransformerNode, error.UnresolvedReferenceTarget, error.InvalidEvidenceCoordinate, error.UnrepresentedObservation => return null,
        else => return err,
    }) orelse return null;
    // Publish only the formal resource state of this matching-index
    // projection. The constructor and position identity are premises
    // of the cut point, so its scalar bits are private to this proof.
    const products = @import("4_semantics/safety/relation_product.zig").Product;
    const Slot = @import("4_semantics/safety/guarded_transformer.zig").Slot;
    const mapping = try arena.alloc(?Slot, inferred.width);
    @memset(mapping, null);
    mapping[0] = @enumFromInt(0);
    mapping[2] = @enumFromInt(1);
    mapping[3] = @enumFromInt(2);
    mapping[4] = @enumFromInt(3);
    const projected = try inferred.effect.projectCoordinates(mapping, context, arena);
    const owned = try context.variable(decision.Relation.coordinate(@enumFromInt(0), .input));
    const entry_backing = try context.variable(decision.Relation.coordinate(@enumFromInt(1), .input));
    const entry_resident = try context.variable(decision.Relation.coordinate(@enumFromInt(2), .input));
    const entry_write = try context.variable(decision.Relation.coordinate(@enumFromInt(3), .input));
    const contract_pre = try context.select(entry_backing, try context.select(entry_write, try context.select(entry_resident, .no, owned), .no), .no);
    const contract_post = try products.fromTransformer(.{ .writes = &.{
        .{ .slot = @enumFromInt(0), .value = .no },
        .{ .slot = @enumFromInt(2), .value = .yes },
    } }, context, arena);
    const published = try projected.publishContract(contract_pre, contract_post, context, arena);
    if (!try published.covers(projected, context) or !try projected.covers(published, context))
        return error.IndexedTransferContractMismatch;
    // Exercise the published contract in another frame and compose
    // the caller's subsequent observation of the destination.
    const actuals: []const Slot = &.{ @enumFromInt(4), @enumFromInt(2), @enumFromInt(0), @enumFromInt(5) };
    const applied = try published.rebase(actuals, 6, context, arena);
    const caller_owned = try context.variable(decision.Relation.coordinate(actuals[0], .input));
    const caller_live = try context.variable(decision.Relation.coordinate(actuals[1], .input));
    const caller_resident = try context.variable(decision.Relation.coordinate(actuals[2], .input));
    const caller_write = try context.variable(decision.Relation.coordinate(actuals[3], .input));
    const vacant_owner = try context.select(caller_resident, .no, caller_owned);
    const writable = try context.select(caller_write, vacant_owner, .no);
    const entry = try context.select(caller_live, writable, .no);
    const readable = try context.select(caller_live, caller_resident, .no);
    const observe: products = .{ .violates = try context.select(readable, .no, .yes) };
    const use = try applied.then(observe, context, arena);
    if (!try use.establishes(entry, readable, context) or
        use.violates != try context.select(entry, .no, .yes))
        return error.IndexedTransferContractMismatch;
    const alias: []const Slot = &.{ actuals[2], actuals[1], actuals[2], actuals[3] };
    if (published.rebase(alias, 6, context, arena)) |_| {
        return error.IndexedTransferContractMismatch;
    } else |err| {
        if (err != error.UnprovedSeparation) return err;
    }
    const name = semantic.text(semantic.declaration(function.declaration).name);
    std.debug.print("indexed_transfer function={s} custody_transferred=true stale_occupied_or_unauthorized_rejected=true contract_published=true caller_observation_proved=true overlapping_mapping_rejected=true\n", .{name});
    return published;
}

fn measureUnsignedFieldForwarding(
    semantic: *const @import("4_semantics/global/graph.zig").GlobalSemanticGraph,
    function: @import("4_semantics/global/graph.zig").Function,
    allocator: std.mem.Allocator,
) !void {
    const types = @import("4_semantics/global/types.zig");
    const forwarding = @import("4_semantics/safety/lexical_forwarding.zig");
    const inputs = semantic.binding_refs.items[function.input_bindings.start..][0..function.input_bindings.len];
    const outputs = semantic.binding_refs.items[function.output_bindings.start..][0..function.output_bindings.len];
    for (inputs, 0..) |input, input_index| {
        if (!types.isBuiltin(semantic, semantic.binding(input).ty, .UIntNative)) continue;
        for (outputs, 0..) |output, output_index| {
            const fields = types.fields(semantic, semantic.binding(output).ty) orelse continue;
            for (semantic.fields.items[fields.start..][0..fields.len], 0..) |field, field_index| {
                if (!types.isBuiltin(semantic, field.ty, .UIntNative)) continue;
                if (!try forwarding.provesUnsignedField(allocator, semantic, function, input_index, output_index, field_index)) continue;
                const name = semantic.text(semantic.declaration(function.declaration).name);
                std.debug.print("unsigned_field_forwarding function={s} input={d} output={d} field={s}\n", .{
                    name, input_index, output_index, semantic.text(field.name),
                });
            }
        }
    }
}

fn reachesBefore(
    flow: @import("4_semantics/safety/structured_flow.zig").Flow,
    entry: usize,
    target: usize,
    excluded: ?usize,
    allocator: std.mem.Allocator,
) !bool {
    var seen = try std.DynamicBitSetUnmanaged.initEmpty(allocator, flow.blocks.len);
    defer seen.deinit(allocator);
    var pending: std.ArrayList(usize) = .empty;
    defer pending.deinit(allocator);
    try pending.append(allocator, entry);
    while (pending.pop()) |index| {
        if (index == excluded or seen.isSet(index)) continue;
        if (index == target) return true;
        seen.set(index);
        for (flow.blocks[index].successors) |next| if (next) |successor| try pending.append(allocator, successor);
    }
    return false;
}

fn verifyCheckedBranchOrder(
    semantic: *const @import("4_semantics/global/graph.zig").GlobalSemanticGraph,
    body: @import("4_semantics/global/graph.zig").GlobalBlockId,
    guard_body: @TypeOf(body),
    guard: @import("4_semantics/global/graph.zig").GlobalNodeId,
    access: @TypeOf(guard),
    earlier_access: ?@TypeOf(guard),
    allocator: std.mem.Allocator,
) !bool {
    const flow = try @import("4_semantics/safety/structured_flow.zig").Flow.lower(allocator, semantic, body);
    defer flow.deinit(allocator);
    var selected_entry: ?usize = null;
    var check: ?usize = null;
    var preparation: ?usize = null;
    var earlier: ?usize = null;
    for (flow.blocks, 0..) |block, index| switch (block.action) {
        .switch_case => |case| {
            if (semantic.switch_cases.items[@intFromEnum(case.case)].body == guard_body)
                selected_entry = block.successors[0];
        },
        .statement => |statement| {
            if (statement == guard) {
                check = index;
                continue;
            }
            var evaluated = try @import("4_semantics/global/reachability.zig").localStatementNodes(allocator, semantic, statement);
            defer evaluated.deinit();
            if (earlier_access) |previous| {
                if (evaluated.contains(previous)) {
                    if (earlier != null) return false;
                    earlier = index;
                }
            }
            if (evaluated.contains(access)) {
                if (preparation != null) return false;
                preparation = index;
            }
        },
        else => {},
    };
    const entry = selected_entry orelse return false;
    const target = preparation orelse return false;
    const excluded = check orelse return false;
    if (!try reachesBefore(flow, entry, target, null, allocator) or
        try reachesBefore(flow, entry, target, excluded, allocator)) return false;
    if (earlier_access != null) {
        const previous = earlier orelse return false;
        if (!try reachesBefore(flow, previous, target, null, allocator) or
            try reachesBefore(flow, target, previous, null, allocator)) return false;
    }
    return true;
}

fn returnsMovedBinding(
    semantic: *const @import("4_semantics/global/graph.zig").GlobalSemanticGraph,
    statement: @import("4_semantics/global/graph.zig").GlobalNodeId,
    output: @import("4_semantics/global/graph.zig").GlobalBindingId,
    owner: @TypeOf(output),
) bool {
    const node = semantic.node(statement).content;
    if (node != .assignment or node.assignment.binding != output) return false;
    const value = semantic.node(node.assignment.value).content;
    if (value != .choice_literal) return false;
    const payload = semantic.node(value.choice_literal.payload orelse return false).content;
    if (payload != .move_value) return false;
    const source = semantic.node(payload.move_value).content;
    return source == .binding_use and source.binding_use == owner;
}

fn measureCheckedReservation(
    semantic: *const @import("4_semantics/global/graph.zig").GlobalSemanticGraph,
    function: @import("4_semantics/global/graph.zig").Function,
    allocator: std.mem.Allocator,
) !void {
    const graph = @import("4_semantics/global/graph.zig");
    const inference = @import("4_semantics/safety/transformer_graph.zig");
    const body = function.body orelse return;
    var nodes = try @import("4_semantics/global/reachability.zig").localBodyNodes(allocator, semantic, body);
    defer nodes.deinit();
    const registry = @import("4_semantics/primitives/registry.zig");
    var iter = nodes.keyIterator();
    while (iter.next()) |node| {
        const statement = node.*;
        const checked = inference.checkedOperands(semantic, statement) orelse continue;
        if (checked != .allocations) continue;
        const preserved = semantic.node(checked.allocations[0]).content;
        const acquired = semantic.node(checked.allocations[1]).content;
        if (preserved != .binding_use or acquired != .address_of) continue;
        const owner = semantic.node(acquired.address_of).content;
        if (owner != .binding_use or owner.binding_use == preserved.binding_use) continue;
        const block_id: graph.GlobalBlockId = for (semantic.blocks.items, 0..) |block, index| {
            const statements = semantic.node_refs.items[block.nodes.start..][0..block.nodes.len];
            if (std.mem.indexOfScalar(graph.GlobalNodeId, statements, statement) != null)
                break @enumFromInt(index);
        } else continue;

        var context: SafetyDecision.Context = .{ .allocator = allocator };
        defer context.deinit();
        var workspace = std.heap.ArenaAllocator.init(allocator);
        defer workspace.deinit();
        const bindings = [_]graph.GlobalBindingId{ preserved.binding_use, owner.binding_use };
        const summary = (try inference.inferCallEffect(semantic, block_id, statement, &bindings, &.{}, .{
            .extra_slots = 4,
            .custody = bindings[1..],
            .observed_backings = &.{.{ .binding = bindings[0], .live = @enumFromInt(2) }},
            .authority = &.{
                .{ .binding = bindings[0], .read = @enumFromInt(4) },
                .{ .binding = bindings[1], .read = @enumFromInt(5) },
            },
            .reservation_checks = &.{.{ .statement = statement, .separated = @enumFromInt(3) }},
        }, &context, workspace.allocator())) orelse return error.CompiledReservationMismatch;
        const live = try context.variable(SafetyDecision.Relation.coordinate(@enumFromInt(2), .input));
        const occupied = try context.variable(SafetyDecision.Relation.coordinate(@enumFromInt(1), .input));
        const read_preserved = try context.variable(SafetyDecision.Relation.coordinate(@enumFromInt(4), .input));
        const read_acquired = try context.variable(SafetyDecision.Relation.coordinate(@enumFromInt(5), .input));
        const authorized = try context.select(read_preserved, read_acquired, .no);
        const ready = try context.select(live, try context.select(occupied, authorized, .no), .no);
        const separated = try context.variable(SafetyDecision.Relation.coordinate(@enumFromInt(3), .input));
        if (try summary.effect.returnDomain(&context) != ready or
            summary.effect.violates != try context.select(ready, .no, .yes) or
            !try summary.effect.establishes(ready, separated, &context))
            return error.CompiledReservationMismatch;
        var checked_metadata: ?struct { node: graph.GlobalNodeId, effect: SafetyProduct } = null;
        var candidates = nodes.keyIterator();
        while (candidates.next()) |candidate| {
            const node_value = semantic.node(candidate.*).content;
            if (node_value != .function_call or node_value.function_call.callee_value != null) continue;
            const call = node_value.function_call;
            const primitive = semantic.function(call.callee).safety_primitive;
            if (primitive != .prepare_allocation_metadata) continue;
            const arguments = semantic.node(call.input).content;
            if (arguments != .struct_value_literal or arguments.struct_value_literal.fields.len != 1 or
                arguments.struct_value_literal.assumed_fields.len != 0) continue;
            const actual = semantic.node(semantic.value_fields.items[arguments.struct_value_literal.fields.start].value).content;
            if (actual != .address_of) continue;
            const target = semantic.node(actual.address_of).content;
            if (target != .binding_use or target.binding_use != owner.binding_use) continue;

            const accesses = registry.memoryAccesses(primitive) orelse return error.CompiledReservationMismatch;
            const backing_write = try context.variable(@enumFromInt(6));
            var write_ready: SafetyDecision.Formula = .yes;
            for (accesses) |access| {
                if (access.input != 0) return error.CompiledReservationMismatch;
                const permission: SafetyDecision.Formula = switch (access.region) {
                    .direct => if (!access.write) try context.variable(@enumFromInt(5)) else return error.CompiledReservationMismatch,
                    .allocation_backing => if (access.write)
                        try context.select(try context.variable(@enumFromInt(3)), backing_write, .no)
                    else
                        return error.CompiledReservationMismatch,
                };
                write_ready = try context.select(permission, write_ready, .no);
            }
            const arena = workspace.allocator();
            const access_check = try SafetyProduct.fromTransformer(.{
                .returns = write_ready,
                .violates = try context.select(write_ready, .no, .yes),
            }, &context, arena);
            const guarded = try summary.effect.then(access_check, &context, arena);
            const writable = try context.variable(SafetyDecision.Relation.coordinate(@enumFromInt(6), .input));
            const admitted = try context.select(ready, writable, .no);
            if (try guarded.returnDomain(&context) != admitted or
                guarded.violates != try context.select(admitted, .no, .yes) or
                !try guarded.establishes(admitted, separated, &context))
                return error.CompiledReservationMismatch;
            const ordered = try verifyCheckedBranchOrder(semantic, body, block_id, statement, candidate.*, null, allocator);
            if (ordered) checked_metadata = .{ .node = candidate.*, .effect = guarded };
            std.debug.print("compiled_reservation_metadata_access function={s} checked_receipt_matches_write=true guard_then_access_verified=true checked_branch_order_verified={}\n", .{
                semantic.text(semantic.declaration(function.declaration).name), ordered,
            });
            break;
        }
        if (function.output_bindings.len == 1) {
            const output = semantic.binding_refs.items[function.output_bindings.start];
            var returns = nodes.keyIterator();
            while (returns.next()) |candidate| {
                if (!returnsMovedBinding(semantic, candidate.*, output, owner.binding_use)) continue;
                const ordered = try verifyCheckedBranchOrder(semantic, body, block_id, statement, candidate.*, null, allocator);
                if (!ordered) continue;
                const variant = inference.owningChoiceVariant(semantic, semantic.binding(output).ty) orelse continue;
                const result_block: graph.GlobalBlockId = for (semantic.blocks.items, 0..) |block, index| {
                    const statements = semantic.node_refs.items[block.nodes.start..][0..block.nodes.len];
                    if (std.mem.indexOfScalar(graph.GlobalNodeId, statements, candidate.*) != null)
                        break @enumFromInt(index);
                } else continue;
                const arena = workspace.allocator();
                const moved = (try inference.inferStatementSequence(semantic, result_block, &.{candidate.*}, &.{ bindings[1], output }, &.{}, .{
                    .extra_slots = 2,
                    .custody = bindings[1..],
                    .choice_payloads = &.{.{ .binding = output, .variant = variant, .initialized = @enumFromInt(2), .occupied = @enumFromInt(3) }},
                }, &context, arena)) orelse return error.CompiledReservationMismatch;
                const result_effect = try moved.effect.rebase(&.{ @enumFromInt(1), @enumFromInt(7), @enumFromInt(8), @enumFromInt(9) }, 10, &context, arena);
                const composed = try summary.effect.then(result_effect, &context, arena);
                const result_occupied = try context.variable(SafetyDecision.Relation.coordinate(@enumFromInt(9), .input));
                const result_initialized = try context.variable(SafetyDecision.Relation.coordinate(@enumFromInt(8), .input));
                const admitted = try context.select(result_occupied, .no, ready);
                const variants = @import("4_semantics/global/types.zig").variants(semantic, semantic.binding(output).ty).?;
                const tag = try context.variable(SafetyDecision.Relation.coordinate(@enumFromInt(7), .input));
                const owning_tag = if (@intFromEnum(variant) == variants.start) try context.select(tag, .no, .yes) else tag;
                const packed_result = try context.select(owning_tag, try context.select(result_initialized, result_occupied, .no), .no);
                const installed = try context.select(occupied, .no, packed_result);
                if (try composed.returnDomain(&context) != admitted or
                    !try composed.establishes(admitted, try context.select(installed, separated, .no), &context))
                    return error.CompiledReservationMismatch;
                if (checked_metadata) |metadata| {
                    if (try verifyCheckedBranchOrder(semantic, body, block_id, statement, candidate.*, metadata.node, allocator)) {
                        const complete_fragment = try metadata.effect.then(result_effect, &context, arena);
                        const backing_writable = try context.variable(SafetyDecision.Relation.coordinate(@enumFromInt(6), .input));
                        const metadata_entry = try context.select(admitted, backing_writable, .no);
                        if (try complete_fragment.returnDomain(&context) != metadata_entry or
                            !try complete_fragment.establishes(metadata_entry, try context.select(installed, separated, .no), &context))
                            return error.CompiledReservationMismatch;
                        // This fragment starts after acquisition has bound
                        // the local owner and before a result has been stored.
                        const entry = try SafetyProduct.fromTransformer(.{ .writes = &.{
                            .{ .slot = @enumFromInt(1), .value = .yes },
                            .{ .slot = @enumFromInt(9), .value = .no },
                        } }, &context, arena);
                        const scoped = try entry.then(complete_fragment, &context, arena);
                        const Slot = @import("4_semantics/safety/guarded_transformer.zig").Slot;
                        const actuals: []const Slot = &.{
                            @enumFromInt(2), @enumFromInt(3), @enumFromInt(4), @enumFromInt(5),
                            @enumFromInt(6), @enumFromInt(7), @enumFromInt(8), @enumFromInt(9),
                        };
                        const compact = try scoped.projectCoordinates(&.{
                            null,            null,            @enumFromInt(0), @enumFromInt(1), @enumFromInt(2),
                            @enumFromInt(3), @enumFromInt(4), @enumFromInt(5), @enumFromInt(6), @enumFromInt(7),
                        }, &context, arena);
                        const instantiated = try compact.rebase(actuals, 10, &context, arena);
                        const caller_ready = try context.select(live, try context.select(authorized, backing_writable, .no), .no);
                        if (try instantiated.returnDomain(&context) != caller_ready or
                            instantiated.violates != try context.select(caller_ready, .no, .yes) or
                            !try instantiated.establishes(caller_ready, try context.select(packed_result, separated, .no), &context))
                            return error.CompiledReservationMismatch;
                        var errors = nodes.keyIterator();
                        while (errors.next()) |error_node| {
                            const assignment = semantic.node(error_node.*).content;
                            if (assignment != .assignment or assignment.assignment.binding != output) continue;
                            const value = semantic.node(assignment.assignment.value).content;
                            if (value != .choice_literal or value.choice_literal.variant == variant) continue;
                            const payload = semantic.node(value.choice_literal.payload orelse continue).content;
                            if (payload != .move_value) continue;
                            const source = semantic.node(payload.move_value).content;
                            if (source != .binding_use) continue;
                            const error_block: graph.GlobalBlockId = for (semantic.blocks.items, 0..) |block, index| {
                                const statements = semantic.node_refs.items[block.nodes.start..][0..block.nodes.len];
                                if (std.mem.indexOfScalar(graph.GlobalNodeId, statements, error_node.*) != null)
                                    break @enumFromInt(index);
                            } else continue;
                            const owner_initializer = semantic.binding(owner.binding_use).initialization;
                            const payload_owner = if (owner_initializer) |initializer| blk: {
                                const move = semantic.node(initializer).content;
                                if (move != .move_value) break :blk owner.binding_use;
                                const binding = semantic.node(move.move_value).content;
                                break :blk if (binding == .binding_use) binding.binding_use else owner.binding_use;
                            } else owner.binding_use;
                            const selector = for (semantic.switches.items) |selection| {
                                if (!selection.exhaustive or selection.cases.len != 2 or selection.default_block != null) continue;
                                const arms = semantic.switch_cases.items[selection.cases.start..][0..2];
                                for (arms, 0..) |arm, index| {
                                    if (arm.body != error_block or arm.payload_binding != source.binding_use or arm.payload_mode != .move) continue;
                                    const success = arms[1 - index];
                                    if (success.payload_binding == payload_owner and success.payload_mode == .move)
                                        break;
                                } else continue;
                                const ty = semantic.node(selection.expression).ty orelse continue;
                                const input_variants = @import("4_semantics/global/types.zig").variants(semantic, ty) orelse continue;
                                if (input_variants.len != 2) continue;
                                const owning_arm = if (arms[0].payload_binding == payload_owner) arms[0] else arms[1];
                                break @intFromEnum(owning_arm.variant) != input_variants.start;
                            } else continue;
                            const failed = (inference.inferStatementSequence(semantic, error_block, &.{error_node.*}, &.{ output, source.binding_use }, &.{}, .{
                                .extra_slots = 2,
                                .plain_payload_inputs = &.{source.binding_use},
                                .choice_payloads = &.{.{ .binding = output, .variant = variant, .initialized = @enumFromInt(2), .occupied = @enumFromInt(3) }},
                            }, &context, arena) catch |err| switch (err) {
                                error.UnsupportedTransformerNode, error.MissingCoordinate => continue,
                                else => return err,
                            }) orelse continue;
                            const error_effect = try failed.effect.rebase(&.{ @enumFromInt(7), @enumFromInt(10), @enumFromInt(8), @enumFromInt(9) }, 11, &context, arena);
                            const reset = try SafetyProduct.fromTransformer(.{ .writes = &.{
                                .{ .slot = @enumFromInt(3), .value = .no },
                                .{ .slot = @enumFromInt(9), .value = .no },
                                .{ .slot = @enumFromInt(10), .value = .yes },
                            } }, &context, arena);
                            const forwarded = try reset.then(error_effect, &context, arena);
                            const payload_live = try context.variable(SafetyDecision.Relation.coordinate(@enumFromInt(10), .input));
                            if (!try forwarded.establishes(.yes, try context.select(payload_live, .no, .yes), &context))
                                return error.CompiledReservationMismatch;
                            const failed_result = try forwarded.project(10, &context, arena);
                            const outcome: Slot = @enumFromInt(10);
                            const input_tag = try context.variable(SafetyDecision.Relation.coordinate(outcome, .input));
                            const success_entry = if (selector) input_tag else try context.select(input_tag, .no, .yes);
                            const alternatives = try SafetyProduct.branch(success_entry, instantiated, failed_result, &context, arena);
                            const error_entry = try context.select(success_entry, .no, .yes);
                            const error_result = try context.select(owning_tag, .no, try context.select(result_initialized, try context.select(result_occupied, .no, .yes), .no));
                            const expected_domain = try context.select(success_entry, caller_ready, .yes);
                            const admitted_success = try context.select(success_entry, caller_ready, .no);
                            if (try alternatives.returnDomain(&context) != expected_domain or
                                alternatives.violates != try context.select(expected_domain, .no, .yes) or
                                !try alternatives.establishes(error_entry, try context.select(separated, .no, error_result), &context) or
                                !try alternatives.establishes(admitted_success, try context.select(separated, packed_result, .no), &context))
                                return error.CompiledReservationMismatch;
                            std.debug.print("compiled_reservation_outcomes function={s} matched_outcome_controls_separation_and_admission=true\n", .{
                                semantic.text(semantic.declaration(function.declaration).name),
                            });
                            break;
                        }
                        std.debug.print("compiled_reservation_prepared_result function={s} checked_metadata_path_composed=true private_owner_projected=true caller_obligations_preserved=true\n", .{
                            semantic.text(semantic.declaration(function.declaration).name),
                        });
                    }
                }
                std.debug.print("compiled_reservation_result function={s} checked_receipt_moved_into_result=true guard_and_payload_move_composed=true\n", .{
                    semantic.text(semantic.declaration(function.declaration).name),
                });
            }
        }
        std.debug.print("compiled_reservation_check function={s} live_receipt_and_custody_required=true read_authority_required=true separates_on_normal_return=true\n", .{
            semantic.text(semantic.declaration(function.declaration).name),
        });
    }
}

fn measureOpaqueRelocation(
    io: std.Io,
    semantic: *const @import("4_semantics/global/graph.zig").GlobalSemanticGraph,
    function: @import("4_semantics/global/graph.zig").Function,
    allocator: std.mem.Allocator,
) !void {
    const graph = @import("4_semantics/global/graph.zig");
    const inference = @import("4_semantics/safety/transformer_graph.zig");
    const body_id = function.body orelse return;
    const body = semantic.blocks.items[@intFromEnum(body_id)];
    const statements = semantic.node_refs.items[body.nodes.start..][0..body.nodes.len];
    for (statements, 0..) |statement, statement_index| {
        const node = semantic.node(statement).content;
        if (node != .function_call or node.function_call.callee_value != null or
            semantic.function(node.function_call.callee).safety_primitive != .trusted_opaque_relocate) continue;
        const input = semantic.node(node.function_call.input).content;
        if (input != .struct_value_literal or input.struct_value_literal.fields.len != 2) continue;
        const actuals = semantic.value_fields.items[input.struct_value_literal.fields.start..][0..2];
        var backings: [2]inference.Evidence.ObservedBacking = undefined;
        var indices: [2]graph.GlobalNodeId = undefined;
        for (actuals, &backings, &indices, 0..) |actual, *backing, *slot_index, index| {
            const acquired = inference.slotAcquisition(semantic, body_id, statement, actual.value) orelse break;
            slot_index.* = acquired.index;
            const base = semantic.node(acquired.allocation).content;
            if (base != .binding_use) break;
            backing.* = .{ .binding = base.binding_use, .live = @enumFromInt(index + 4) };
        } else {
            if (backings[0].binding == backings[1].binding) continue;
            if (statement_index == 0) continue;
            const guard = statements[statement_index - 1];
            if (inference.checkedByteRanges(semantic, guard) == null) continue;
            var context: SafetyDecision.Context = .{ .allocator = allocator };
            defer context.deinit();
            var workspace = std.heap.ArenaAllocator.init(allocator);
            defer workspace.deinit();
            const arena = workspace.allocator();
            const evidence: inference.Evidence = .{
                .extra_slots = 8,
                .observed_backings = &backings,
                .relocations = &.{.{
                    .statement = statement,
                    .source = @enumFromInt(0),
                    .destination = @enumFromInt(1),
                    .authority = @enumFromInt(2),
                    .relocatable = @enumFromInt(3),
                    .separation = .runtime_check,
                    .dependencies = &.{.{ .value = @enumFromInt(6), .domain = @enumFromInt(7) }},
                }},
            };
            const effect = (try inference.inferStatementSequence(semantic, body_id, &.{ guard, statement }, &.{}, &.{}, evidence, &context, arena)) orelse return error.CompiledRelocationMismatch;
            const unchecked = (try inference.inferCallEffect(semantic, body_id, statement, &.{}, &.{}, evidence, &context, arena)) orelse return error.CompiledRelocationMismatch;
            if (unchecked.effect.violates != .yes or try unchecked.effect.returnDomain(&context) != .no)
                return error.CompiledRelocationMismatch;
            const source_live = try context.variable(SafetyDecision.Relation.coordinate(@enumFromInt(0), .input));
            const destination_live = try context.variable(SafetyDecision.Relation.coordinate(@enumFromInt(1), .input));
            var admitted = try context.select(destination_live, .no, source_live);
            for (2..6) |index| {
                const required = try context.variable(SafetyDecision.Relation.coordinate(@enumFromInt(index), .input));
                admitted = try context.select(required, admitted, .no);
            }
            const post = try context.select(source_live, .no, destination_live);
            if (!try effect.effect.establishes(admitted, post, &context) or
                effect.effect.violates != try context.select(admitted, .no, .yes))
                return error.CompiledRelocationMismatch;
            const scope: []const @import("4_semantics/safety/guarded_transformer.zig").Slot = &.{
                @enumFromInt(0), @enumFromInt(1), @enumFromInt(2), @enumFromInt(3), @enumFromInt(4), @enumFromInt(5), @enumFromInt(6), @enumFromInt(7),
            };
            const relation = try effect.effect.materialize(scope, &context, arena);
            if (try relation.returnDomain(&context) != admitted) return error.CompiledRelocationMismatch;
            const dependency = try context.variable(SafetyDecision.Relation.coordinate(@enumFromInt(6), .input));
            const retained = try context.variable(SafetyDecision.Relation.coordinate(@enumFromInt(7), .input));
            const expected = try context.select(dependency, .yes, retained);
            const actual = try context.variable(SafetyDecision.Relation.coordinate(@enumFromInt(7), .output));
            const matches = try context.select(actual, expected, try context.select(expected, .no, .yes));
            if (try context.select(matches, .no, relation.returns) != .no)
                return error.CompiledRelocationMismatch;
            std.debug.print("compiled_opaque_relocation function={s} separation=checked_on_normal_return missing_guard_rejected=true custody_transferred=true dependencies_retained=true\n", .{
                semantic.text(semantic.declaration(function.declaration).name),
            });
            try measureRelocationContinuation(semantic, function, effect.effect, scope, admitted, &context, arena);
            const callee_id = for (semantic.functions.items, 0..) |candidate, ordinal| {
                if (candidate.body == body_id) break @as(graph.GlobalFunctionId, @enumFromInt(ordinal));
            } else continue;
            try measureRelocationLoopIndices(semantic, callee_id, indices, .{ backings[0].binding, backings[1].binding }, .{ .effect = effect.effect, .context = &context, .workspace = &workspace, .io = io });
        }
    }
}

const RelocationExperiment = struct {
    effect: SafetyProduct,
    context: *SafetyDecision.Context,
    workspace: *std.heap.ArenaAllocator,
    io: std.Io,
};

fn measureRelocationLoopIndices(
    semantic: *const @import("4_semantics/global/graph.zig").GlobalSemanticGraph,
    callee: @import("4_semantics/global/graph.zig").GlobalFunctionId,
    indices: [2]@import("4_semantics/global/graph.zig").GlobalNodeId,
    allocation_formals: [2]@import("4_semantics/global/graph.zig").GlobalBindingId,
    experiment: RelocationExperiment,
) !void {
    const allocator = experiment.context.allocator;
    const graph = @import("4_semantics/global/graph.zig");
    const flow_mod = @import("4_semantics/safety/structured_flow.zig");
    const formals = semantic.function(callee).input_bindings;
    const bindings = semantic.binding_refs.items[formals.start..][0..formals.len];
    var paths: [2]IndexedInput = undefined;
    for (indices, &paths) |index, *path| {
        const projection = semantic.node(index).content;
        if (projection != .struct_field_access) return;
        const record = semantic.node(projection.struct_field_access.value).content;
        if (record != .binding_use) return;
        path.* = .{
            .argument = std.mem.indexOfScalar(graph.GlobalBindingId, bindings, record.binding_use) orelse return,
            .field = projection.struct_field_access.field_index,
        };
    }
    for (semantic.functions.items) |caller| {
        const body = caller.body orelse continue;
        const flow = try flow_mod.Flow.lower(allocator, semantic, body);
        defer flow.deinit(allocator);
        for (flow.blocks) |block| {
            if (block.action != .condition) continue;
            const loop = semantic.node(block.action.condition.statement).content;
            if (loop != .while_statement) continue;
            const condition = semantic.node(loop.while_statement.condition).content;
            if (condition != .comparison or condition.comparison.operator != .less_than) continue;
            const cursor = semantic.node(condition.comparison.left).content;
            if (cursor != .binding_use or !try unaddressedNativeScalar(semantic, allocator, body, cursor.binding_use)) continue;
            const scope = semantic.blocks.items[@intFromEnum(loop.while_statement.body)];
            const statements = semantic.node_refs.items[scope.nodes.start..][0..scope.nodes.len];
            for (statements, 0..) |statement, ordinal| {
                const node = semantic.node(statement).content;
                if (node != .function_call or node.function_call.callee_value != null or node.function_call.callee != callee) continue;
                // Both descriptors are initialized in a straight-line prefix.
                // Since the scalar has no address, their calls cannot rebind it.
                for (statements[0..ordinal]) |prior| {
                    const declaration = semantic.node(prior).content;
                    if (declaration != .binding_declaration or declaration.binding_declaration == cursor.binding_use) break;
                } else {
                    if (ordinal != 0) {
                        const release = inspectRelocationExit(semantic, flow, block.successors[1], node.function_call.input, allocation_formals);
                        try checkRelocationLoopOperands(semantic, allocator, bindings, paths, loop.while_statement.body, statement, cursor.binding_use, caller, experiment, block.action.condition.statement, release);
                        measureRelocationErrorBranch(semantic, caller, &flow, block.action.condition.statement);
                    }
                }
            }
        }
    }
}

fn measureRelocationErrorBranch(
    semantic: *const @import("4_semantics/global/graph.zig").GlobalSemanticGraph,
    caller: @import("4_semantics/global/graph.zig").Function,
    flow: *const @import("4_semantics/safety/structured_flow.zig").Flow,
    loop: @import("4_semantics/global/graph.zig").GlobalNodeId,
) void {
    const graph = @import("4_semantics/global/graph.zig");
    if (caller.output_bindings.len != 1) return;
    const output = semantic.binding_refs.items[caller.output_bindings.start];
    for (flow.blocks) |block| {
        if (block.action != .switch_value) continue;
        const selection = semantic.switches.items[@intFromEnum(block.action.switch_value)];
        if (!selection.exhaustive or selection.default_block != null or selection.cases.len != 2) continue;
        const selected = semantic.node(selection.expression).content;
        if (selected != .binding_use) continue;
        const initializer = semantic.binding(selected.binding_use).initialization orelse continue;
        // A call returning a record can feed the switch through its result
        // field. Follow that projection to the producer, never a field read
        // of unrelated storage.
        const producer = switch (semantic.node(initializer).content) {
            .struct_field_access => |field| semantic.node(field.value).content,
            else => |content| content,
        };
        const producer_id: ?u32 = if (producer == .function_call and producer.function_call.callee_value == null)
            @intFromEnum(producer.function_call.callee)
        else
            null;
        const producer_name = switch (producer) {
            .function_call => |call| if (call.callee_value == null)
                semantic.text(semantic.declaration(semantic.function(call.callee).declaration).name)
            else
                "<indirect>",
            .virtual_call => "<virtual>",
            else => continue,
        };
        const cases = semantic.switch_cases.items[selection.cases.start..][0..2];
        var success_contains_loop = false;
        var failure_forwards = false;
        for (cases) |case| {
            const variant = semantic.variants.items[@intFromEnum(case.variant)];
            const body = semantic.blocks.items[@intFromEnum(case.body)];
            const statements = semantic.node_refs.items[body.nodes.start..][0..body.nodes.len];
            const name = semantic.text(variant.name);
            if (std.mem.eql(u8, name, "ok")) {
                success_contains_loop = std.mem.indexOfScalar(graph.GlobalNodeId, statements, loop) != null;
            } else if (std.mem.eql(u8, name, "error")) {
                if (statements.len != 1 or (body.ret_val != null and body.ret_val.? != statements[0])) continue;
                const statement = semantic.node(statements[0]).content;
                if (statement != .assignment or statement.assignment.binding != output) continue;
                const assigned = semantic.node(statement.assignment.value).content;
                if (assigned != .choice_literal) continue;
                const returned = semantic.variants.items[@intFromEnum(assigned.choice_literal.variant)];
                const input_type = variant.payload_type orelse continue;
                const output_type = returned.payload_type orelse continue;
                if (!std.mem.eql(u8, semantic.text(returned.name), name) or
                    !@import("4_semantics/global/types.zig").equal(semantic, input_type, output_type)) continue;
                const moved = semantic.node(assigned.choice_literal.payload orelse continue).content;
                if (moved != .move_value) continue;
                const payload = semantic.node(moved.move_value).content;
                failure_forwards = payload == .binding_use and payload.binding_use == case.payload_binding;
            }
        }
        if (success_contains_loop and failure_forwards) {
            std.debug.print("compiled_growth_error_arm function={s} producer={s} producer_id={?d} error_forwarded=true collection_untouched_in_arm=true\n", .{
                semantic.text(semantic.declaration(caller.declaration).name), producer_name, producer_id,
            });
            return;
        }
    }
}

const RelocationExit = struct {
    release: bool = false,
    publication: bool = false,
    backing_field: ?u32 = null,
    invalidation: ?@import("4_semantics/global/graph.zig").GlobalFunctionId = null,
};

fn inspectRelocationExit(
    semantic: *const @import("4_semantics/global/graph.zig").GlobalSemanticGraph,
    flow: @import("4_semantics/safety/structured_flow.zig").Flow,
    exit: ?usize,
    relocation_input: @import("4_semantics/global/graph.zig").GlobalNodeId,
    formals: [2]@import("4_semantics/global/graph.zig").GlobalBindingId,
) RelocationExit {
    var result: RelocationExit = .{};
    const inference = @import("4_semantics/safety/transformer_graph.zig");
    const namedActual = @import("4_semantics/safety/ordered_observation.zig").namedActual;
    const input = semantic.node(relocation_input).content;
    if (input != .struct_value_literal) return result;
    const fields = input.struct_value_literal.fields;
    const actual = namedActual(semantic, semantic.value_fields.items[fields.start..][0..fields.len], semantic.binding(formals[0]).name) orelse return result;
    const before = inference.borrowedField(semantic, actual) orelse return result;
    const release_block = flow.blocks[exit orelse return result];
    const successor = release_block.action;
    if (successor != .statement) return result;
    const release = semantic.node(successor.statement).content;
    if (release != .function_call or release.function_call.callee_value != null) return result;
    const destroyed = @import("4_semantics/global/standard_contracts.zig").deinitializedType(semantic, release.function_call.callee) orelse return result;
    const args = semantic.node(release.function_call.input).content;
    if (args != .struct_value_literal or args.struct_value_literal.fields.len != 1) return result;
    const receiver = semantic.value_fields.items[args.struct_value_literal.fields.start].value;
    const after = inference.borrowedField(semantic, receiver) orelse return result;
    const pointer = semantic.semanticType(semantic.node(receiver).ty orelse return result);
    result.release = before.binding == after.binding and before.field == after.field and
        pointer == .pointer and @import("4_semantics/global/types.zig").equal(semantic, pointer.pointer.child, destroyed);
    if (!result.release) return result;
    result.backing_field = before.field;
    const destination = namedActual(semantic, semantic.value_fields.items[fields.start..][0..fields.len], semantic.binding(formals[1]).name) orelse return result;
    const destination_node = semantic.node(destination).content;
    if (destination_node != .address_of) return result;
    const destination_owner = semantic.node(destination_node.address_of).content;
    if (destination_owner != .binding_use) return result;

    const invalidation = flow.blocks[release_block.successors[0] orelse return result];
    if (invalidation.action != .statement or semantic.node(invalidation.action.statement).content != .function_call)
        return result;
    const invalidation_call = semantic.node(invalidation.action.statement).content.function_call;
    if (invalidation_call.callee_value != null) return result;
    const invalidation_input = semantic.node(invalidation_call.input).content;
    if (invalidation_input != .struct_value_literal or invalidation_input.struct_value_literal.fields.len != 1 or
        semantic.function(invalidation_call.callee).input_bindings.len != 1) return result;
    const base_value = semantic.value_fields.items[invalidation_input.struct_value_literal.fields.start].value;
    const base_argument = semantic.node(base_value).content;
    if (base_argument != .binding_use or base_argument.binding_use != before.binding) return result;
    result.invalidation = invalidation_call.callee;
    const commit = flow.blocks[invalidation.successors[0] orelse return result].action;
    if (commit != .statement or semantic.node(commit.statement).content != .replacement) return result;
    const plan = @import("4_semantics/global/replacement.zig").plan(semantic, commit.statement) catch return result;
    const write = semantic.node(plan.write).content;
    if (write != .pointer_assignment) return result;
    const base = semantic.node(write.pointer_assignment.pointer).content;
    if (base != .binding_use or base.binding_use != before.binding) return result;
    const prepared = semantic.binding(plan.prepared);
    const literal = semantic.node(prepared.initialization orelse return result).content;
    if (literal != .struct_value_literal) return result;
    const record_fields = @import("4_semantics/global/types.zig").fields(semantic, prepared.ty) orelse return result;
    if (before.field >= record_fields.len) return result;
    const field_name = semantic.fields.items[record_fields.start + before.field].name;
    const values = literal.struct_value_literal.fields;
    const replacement_value = namedActual(semantic, semantic.value_fields.items[values.start..][0..values.len], field_name) orelse return result;
    const moved = semantic.node(replacement_value).content;
    if (moved != .move_value) return result;
    const owner = semantic.node(moved.move_value).content;
    result.publication = owner == .binding_use and owner.binding_use == destination_owner.binding_use;
    return result;
}

fn checkRelocationLoopOperands(
    semantic: *const @import("4_semantics/global/graph.zig").GlobalSemanticGraph,
    allocator: std.mem.Allocator,
    bindings: []const @import("4_semantics/global/graph.zig").GlobalBindingId,
    paths: [2]IndexedInput,
    body: @import("4_semantics/global/graph.zig").GlobalBlockId,
    statement: @import("4_semantics/global/graph.zig").GlobalNodeId,
    cursor: @import("4_semantics/global/graph.zig").GlobalBindingId,
    caller: @import("4_semantics/global/graph.zig").Function,
    experiment: RelocationExperiment,
    loop_statement: @import("4_semantics/global/graph.zig").GlobalNodeId,
    release: RelocationExit,
) !void {
    const forwarding = @import("4_semantics/safety/lexical_forwarding.zig");
    const block = semantic.blocks.items[@intFromEnum(body)];
    const statements = semantic.node_refs.items[block.nodes.start..][0..block.nodes.len];
    const call_ordinal = std.mem.indexOfScalar(@TypeOf(statement), statements, statement) orelse return;
    var nodes = try @import("4_semantics/global/reachability.zig").localBodyNodes(allocator, semantic, body);
    defer nodes.deinit();
    var iter = nodes.keyIterator();
    while (iter.next()) |id| {
        const action = semantic.node(id.*).content;
        if (action == .assignment and action.assignment.binding == cursor and
            std.mem.indexOfScalar(@TypeOf(statement), statements[call_ordinal + 1 ..], id.*) == null)
            return;
    }
    const node = semantic.node(statement).content;
    const input = semantic.node(node.function_call.input).content;
    if (input != .struct_value_literal) return;
    const fields = input.struct_value_literal.fields;
    const actuals = semantic.value_fields.items[fields.start..][0..fields.len];
    for (paths) |path| {
        const name = semantic.binding(bindings[path.argument]).name;
        const actual = @import("4_semantics/safety/ordered_observation.zig").namedActual(semantic, actuals, name) orelse break;
        const forwarded = (try forwarding.forwardedUnsignedArgument(
            allocator,
            semantic,
            body,
            statement,
            actual,
            path.field,
        )) orelse break;
        const origin = semantic.node(forwarded).content;
        if (origin != .binding_use or origin.binding_use != cursor) break;
    } else {
        std.debug.print("compiled_relocation_loop_indices function={s} source_and_destination_read_guard_cursor=true cursor_stable=true\n", .{
            semantic.text(semantic.declaration(caller.declaration).name),
        });
        if (call_ordinal + 2 != statements.len) return;
        try proveRelocationInduction(semantic, body, statements[call_ordinal + 1], cursor, caller, experiment, loop_statement, release);
    }
}

fn proveRelocationInduction(
    semantic: *const @import("4_semantics/global/graph.zig").GlobalSemanticGraph,
    body: @import("4_semantics/global/graph.zig").GlobalBlockId,
    advance: @import("4_semantics/global/graph.zig").GlobalNodeId,
    cursor: @import("4_semantics/global/graph.zig").GlobalBindingId,
    caller: @import("4_semantics/global/graph.zig").Function,
    experiment: RelocationExperiment,
    loop_statement: @import("4_semantics/global/graph.zig").GlobalNodeId,
    release: RelocationExit,
) !void {
    const inference = @import("4_semantics/safety/transformer_graph.zig");
    const Slot = @import("4_semantics/safety/guarded_transformer.zig").Slot;
    const context = experiment.context;
    const arena = experiment.workspace.allocator();
    const start = std.Io.Timestamp.now(experiment.io, .boot).nanoseconds;
    const entry_nodes = context.nodes.count();
    const entry_capacity = experiment.workspace.queryCapacity();
    const assignment = semantic.node(advance).content;
    if (assignment != .assignment or assignment.assignment.binding != cursor) return;
    const update = (inference.inferStatementSequence(semantic, body, &.{advance}, &.{cursor}, &.{}, .{
        .unsigned_cells = &.{.{ .binding = cursor }},
    }, context, arena) catch |err| switch (err) {
        error.UnsupportedTransformerNode, error.InvalidEvidenceCoordinate => return,
        else => return err,
    }) orelse return;
    const initializer = semantic.node(semantic.binding(cursor).initialization orelse return).content;
    if (initializer != .int_literal or initializer.int_literal != 0) return;
    const condition = semantic.node(semantic.node(loop_statement).content.while_statement.condition).content.comparison;
    const bound = semantic.node(condition.right).content;
    if (bound != .struct_field_access) return;
    const receiver = semantic.node(bound.struct_field_access.value).content;
    if (receiver != .dereference) return;
    const pointer = semantic.node(receiver.dereference.pointer).content;
    if (pointer != .binding_use) return;
    const reference = pointer.binding_use;
    const compiled_guard = (inference.inferWhileGuard(semantic, loop_statement, &.{ cursor, reference }, .{
        .exact_referents = &.{reference},
        .unsigned_cells = &.{ .{ .binding = cursor }, .{ .binding = reference, .field = bound.struct_field_access.field_index } },
    }, context, arena) catch |err| switch (err) {
        error.UnsupportedTransformerNode, error.InvalidEvidenceCoordinate => return,
        else => return err,
    }) orelse return;
    const width = @as(usize, semantic.target.pointerBytes()) * 8;
    const mapping = try arena.alloc(Slot, update.width);
    mapping[0] = @enumFromInt(8);
    const guard_mapping = try arena.alloc(Slot, compiled_guard.width);
    guard_mapping[0] = @enumFromInt(8);
    guard_mapping[1] = @enumFromInt(9 + 3 * width);
    const frame_width = 10 + 3 * width;
    const frame = try arena.alloc(Slot, frame_width);
    for (frame, 0..) |*slot, index| slot.* = @enumFromInt(index);
    var equal: SafetyDecision.Formula = .yes;
    var before: SafetyDecision.Formula = .no;
    var guard: SafetyDecision.Formula = .no;
    var in_range: SafetyDecision.Formula = .no;
    var zero: SafetyDecision.Formula = .yes;
    var within_limit: SafetyDecision.Formula = .yes;
    var strict_advance: SafetyDecision.Formula = .no;
    for (0..width) |bit| {
        mapping[1 + bit] = @enumFromInt(9 + 3 * bit);
        guard_mapping[2 + 2 * bit] = mapping[1 + bit];
        guard_mapping[3 + 2 * bit] = @enumFromInt(11 + 3 * bit);
        const current = try context.variable(SafetyDecision.Relation.coordinate(mapping[1 + bit], .input));
        const query = try context.variable(SafetyDecision.Relation.coordinate(@enumFromInt(10 + 3 * bit), .input));
        const limit = try context.variable(SafetyDecision.Relation.coordinate(@enumFromInt(11 + 3 * bit), .input));
        const same = try context.select(current, query, try context.select(query, .no, .yes));
        equal = try context.select(same, equal, .no);
        before = try unsignedLessBit(context, query, current, before);
        guard = try unsignedLessBit(context, current, limit, guard);
        const next = try context.variable(SafetyDecision.Relation.coordinate(mapping[1 + bit], .output));
        strict_advance = try unsignedLessBit(context, current, next, strict_advance);
        within_limit = try context.select(next, try context.select(limit, within_limit, .no), try context.select(limit, .yes, within_limit));
        zero = try context.select(current, .no, zero);
        in_range = try unsignedLessBit(context, query, limit, in_range);
    }
    const guard_effect = try compiled_guard.effect.rebase(guard_mapping, frame_width, context, arena);
    if (guard_effect.violates != .no or try guard_effect.returnDomain(context) != guard)
        return error.CompiledRelocationInvariantMismatch;
    const source = try context.variable(SafetyDecision.Relation.coordinate(@enumFromInt(0), .input));
    const destination = try context.variable(SafetyDecision.Relation.coordinate(@enumFromInt(1), .input));
    const moved = try context.select(source, .no, destination);
    const pending = try context.select(destination, .no, source);
    const invariant = try context.select(before, moved, pending);
    var pre = try context.select(guard, try context.select(in_range, invariant, .no), .no);
    for (2..6) |index| {
        const requirement = try context.variable(SafetyDecision.Relation.coordinate(@enumFromInt(index), .input));
        pre = try context.select(requirement, pre, .no);
    }
    const selected = try SafetyProduct.branch(equal, experiment.effect, .{}, context, arena);
    const advance_effect = try update.effect.rebase(mapping, frame_width, context, arena);
    const iteration = try (try guard_effect.then(selected, context, arena)).then(advance_effect, context, arena);
    if (!try iteration.establishes(pre, invariant, context) or
        try advance_effect.establishes(pre, invariant, context))
        return error.CompiledRelocationInvariantMismatch;
    const initial = try context.select(zero, try context.select(in_range, pending, .no), .no);
    if (try context.select(invariant, .no, initial) != .no)
        return error.CompiledRelocationInvariantMismatch;
    const exit = try context.select(guard, .no, try context.select(in_range, invariant, .no));
    const old_backing: Slot = @enumFromInt(4);
    const live = try context.variable(SafetyDecision.Relation.coordinate(old_backing, .input));
    const releasable = try context.select(try context.variable(@enumFromInt(0)), .no, try context.variable(old_backing));
    const retire = try SafetyProduct.fromTransformer(.{
        .returns = releasable,
        .violates = try context.select(releasable, .no, .yes),
        .writes = &.{.{ .slot = old_backing, .value = .no }},
    }, context, arena);
    const retired = try context.select(live, .no, moved);
    const live_exit = try context.select(live, exit, .no);
    const live_initial = try context.select(live, initial, .no);
    const repeated = try retire.then(retire, context, arena);
    if (!try retire.establishes(live_exit, retired, context) or try retire.establishes(live_initial, moved, context) or
        try repeated.establishes(live_exit, .yes, context))
        return error.CompiledRelocationInvariantMismatch;
    // The guard and query selection frame the cursor. The relocation
    // effect is closed over the first eight resource coordinates.
    // Check the ranking relation on the cursor update alone.
    const cursor_relation = try advance_effect.materialize(mapping, context, arena);
    const progress = try context.select(strict_advance, within_limit, .no);
    const returning = try iteration.returnDomain(context);
    // Invariant preservation alone also holds for a nonreturning step.
    if (pre == .no or try context.select(returning, .no, pre) != .no or
        try context.select(guard, try context.select(progress, .no, cursor_relation.returns), .no) != .no)
        return error.CompiledRelocationInvariantMismatch;
    std.debug.print("compiled_relocation_induction function={s} pointwise_custody_preserved=true skipped_move_rejected=true source_empty_at_exit=true early_retirement_rejected=true compiled_guard_checked=true bounded_progress_on_normal_return=true compiled_release_matches_source={} compiled_publication_matches_destination={}\n", .{
        semantic.text(semantic.declaration(caller.declaration).name), release.release, release.publication,
    });
    if (release.invalidation) |callee| {
        if (try inferProjectedLifecycle(semantic, semantic.function(callee), context, arena)) |lifecycle| {
            if (release.backing_field == lifecycle.field) return error.CompiledRelocationInvariantMismatch;
            const shape: Slot = @enumFromInt(frame_width);
            const shape_initialized: Slot = @enumFromInt(frame_width + 1);
            const effect = try lifecycle.effect.rebase(&.{ @enumFromInt(8), shape, shape_initialized }, frame_width + 2, context, arena);
            const after_release = try retire.then(effect, context, arena);
            const current_shape = try context.variable(SafetyDecision.Relation.coordinate(shape_initialized, .input));
            const old_shape = try context.variable(SafetyDecision.Relation.coordinate(shape, .input));
            const entry = try context.select(current_shape, live_exit, .no);
            const post = try context.select(old_shape, .no, try context.select(current_shape, retired, .no));
            const returning_exit = try after_release.returnDomain(context);
            if (!try after_release.establishes(entry, post, context) or
                try context.select(returning_exit, .no, entry) != .no)
                return error.CompiledRelocationInvariantMismatch;
            std.debug.print("compiled_growth_exit_effects allocation_retired=true shape_retired=true destination_custody_preserved=true\n", .{});
            if (release.publication) {
                const installed: Slot = @enumFromInt(frame_width + 2);
                const candidate: Slot = @enumFromInt(frame_width + 3);
                const installed_value = try context.variable(installed);
                const release_owner = try SafetyProduct.fromTransformer(.{
                    .returns = installed_value,
                    .violates = try context.select(installed_value, .no, .yes),
                    .writes = &.{.{ .slot = installed, .value = .no }},
                }, context, arena);
                var writes: [2]SafetyDecision.Write = undefined;
                const publication = try SafetyProduct.fromTransformer(
                    try SafetyDecision.Relation.custodyMoveEffect(candidate, installed, .yes, &writes, context),
                    context,
                    arena,
                );
                const installed_entry = try context.variable(SafetyDecision.Relation.coordinate(installed, .input));
                const candidate_entry = try context.variable(SafetyDecision.Relation.coordinate(candidate, .input));
                const new_backing = try context.variable(SafetyDecision.Relation.coordinate(@enumFromInt(5), .input));
                const owners = try context.select(installed_entry, candidate_entry, .no);
                const admitted_exit = try context.select(entry, try context.select(new_backing, owners, .no), .no);
                const published = try (try (try retire.then(release_owner, context, arena)).then(effect, context, arena)).then(publication, context, arena);
                const switched = try context.select(installed_entry, try context.select(candidate_entry, .no, new_backing), .no);
                const publish_post = try context.select(post, switched, .no);
                if (admitted_exit == .no or !try published.establishes(admitted_exit, publish_post, context) or
                    try context.select(try published.returnDomain(context), .no, admitted_exit) != .no or
                    try publication.establishes(admitted_exit, publish_post, context))
                    return error.CompiledRelocationInvariantMismatch;
                std.debug.print("compiled_growth_publication_effect installed_owner_transferred=true old_observations_retired=true early_install_rejected=true\n", .{});
            }
        }
    }
    const elapsed = std.Io.Timestamp.now(experiment.io, .boot).nanoseconds - start;
    const allocated_nodes = context.nodes.count() - entry_nodes;
    const added_arena_capacity = experiment.workspace.queryCapacity() - entry_capacity;
    // Materialize after timing to compare the same retained relation as
    // earlier runs. This measurement does not contribute to proof time.
    const iteration_relation = try iteration.materialize(frame, context, arena);
    const published_nodes = try iteration_relation.reachableNodeCount(context, context.allocator);
    std.debug.print("compiled_relocation_cost function={s} elapsed_us={d} allocated_nodes={d} reachable_iteration_nodes={d} added_arena_capacity_bytes={d}\n", .{
        semantic.text(semantic.declaration(caller.declaration).name),
        @divTrunc(elapsed, 1000),
        allocated_nodes,
        published_nodes,
        added_arena_capacity,
    });
}

fn unsignedLessBit(context: *SafetyDecision.Context, lhs: SafetyDecision.Formula, rhs: SafetyDecision.Formula, lower_bits: SafetyDecision.Formula) !SafetyDecision.Formula {
    return context.select(lhs, try context.select(rhs, lower_bits, .no), try context.select(rhs, .yes, lower_bits));
}

fn unaddressedNativeScalar(
    semantic: *const @import("4_semantics/global/graph.zig").GlobalSemanticGraph,
    allocator: std.mem.Allocator,
    body: @import("4_semantics/global/graph.zig").GlobalBlockId,
    binding: @import("4_semantics/global/graph.zig").GlobalBindingId,
) !bool {
    const types = @import("4_semantics/global/types.zig");
    if (!types.isBuiltin(semantic, semantic.binding(binding).ty, .UIntNative)) return false;
    var nodes = try @import("4_semantics/global/reachability.zig").localBodyNodes(allocator, semantic, body);
    defer nodes.deinit();
    var iter = nodes.keyIterator();
    while (iter.next()) |id| {
        const node = semantic.node(id.*);
        if (node.content != .address_of) continue;
        const target = semantic.node(node.content.address_of).content;
        if (target == .binding_use and target.binding_use == binding) return false;
    }
    return true;
}

fn measureRelocationContinuation(
    semantic: *const @import("4_semantics/global/graph.zig").GlobalSemanticGraph,
    function: @import("4_semantics/global/graph.zig").Function,
    effect: SafetyProduct,
    scope: []const @import("4_semantics/safety/guarded_transformer.zig").Slot,
    admitted: SafetyDecision.Formula,
    context: *SafetyDecision.Context,
    arena: std.mem.Allocator,
) !void {
    const retire = try SafetyProduct.fromTransformer(.{ .writes = &.{.{ .slot = scope[4], .value = .no }} }, context, arena);
    const relocated = try effect.then(retire, context, arena);
    const new_owner = try context.variable(SafetyDecision.Relation.coordinate(scope[1], .input));
    const new_backing = try context.variable(SafetyDecision.Relation.coordinate(scope[5], .input));
    const old_backing = try context.variable(SafetyDecision.Relation.coordinate(scope[4], .input));
    const readable = try context.select(new_owner, new_backing, .no);
    const fresh: SafetyProduct = .{ .violates = try context.select(readable, .no, .yes) };
    const saved: SafetyProduct = .{ .violates = try context.select(old_backing, .no, .yes) };
    const fresh_result = try relocated.then(fresh, context, arena);
    const saved_result = try relocated.then(saved, context, arena);
    if (try fresh_result.returnDomain(context) != admitted or
        fresh_result.violates != effect.violates or saved_result.violates != .yes)
        return error.CompiledRelocationMismatch;
    std.debug.print("compiled_relocation_continuation function={s} fresh_read_proved=true saved_read_rejected=true\n", .{
        semantic.text(semantic.declaration(function.declaration).name),
    });
}

const ProjectedLifecycle = struct { field: u32, effect: SafetyProduct };

fn inferProjectedLifecycle(
    semantic: *const @import("4_semantics/global/graph.zig").GlobalSemanticGraph,
    function: @import("4_semantics/global/graph.zig").Function,
    context: *SafetyDecision.Context,
    arena: std.mem.Allocator,
) !?ProjectedLifecycle {
    const inference = @import("4_semantics/safety/transformer_graph.zig");
    const decision = SafetyDecision;
    const body = function.body orelse return null;
    if (function.input_bindings.len != 1 or function.output_bindings.len != 0) return null;
    const block = semantic.blocks.items[@intFromEnum(body)];
    const binding = semantic.binding_refs.items[function.input_bindings.start];
    var candidate: ?u32 = null;
    for (semantic.node_refs.items[block.nodes.start..][0..block.nodes.len]) |id| {
        const node = semantic.node(id).content;
        if (node != .binding_declaration) continue;
        const local = semantic.binding(node.binding_declaration);
        const projected = inference.borrowedField(semantic, local.initialization orelse continue) orelse continue;
        if (projected.binding != binding) continue;
        if (candidate != null) return null;
        candidate = projected.field;
    }
    const field = candidate orelse return null;
    const inferred = (inference.inferProduct(semantic, body, &.{binding}, &.{}, .{
        .extra_slots = 2,
        .exact_referents = &.{binding},
        .observed_backings = &.{.{ .binding = binding, .field = field, .live = @enumFromInt(1), .initialized = @enumFromInt(2) }},
    }, context, arena, .{}) catch |err| switch (err) {
        error.UnsupportedTransformerNode, error.MissingCallTransformer, error.UnresolvedReferenceTarget, error.MissingCoordinate, error.InvalidEvidenceCoordinate => return null,
        else => return err,
    }) orelse return null;
    const current = try context.variable(decision.Relation.coordinate(@enumFromInt(2), .input));
    const old = try context.variable(decision.Relation.coordinate(@enumFromInt(1), .input));
    const post = try context.select(old, .no, current);
    if (!try inferred.effect.establishes(current, post, context)) return null;
    const relation = try inferred.effect.materialize(&.{ @enumFromInt(0), @enumFromInt(1), @enumFromInt(2) }, context, arena);
    if (try relation.returnDomain(context) != current) return null;
    return .{ .field = field, .effect = inferred.effect };
}

fn measureProjectedLifecycle(
    semantic: *const @import("4_semantics/global/graph.zig").GlobalSemanticGraph,
    function_id: @import("4_semantics/global/graph.zig").GlobalFunctionId,
    function: @import("4_semantics/global/graph.zig").Function,
    allocator: std.mem.Allocator,
) !void {
    const inference = @import("4_semantics/safety/transformer_graph.zig");
    const decision = SafetyDecision;
    var context: decision.Context = .{ .allocator = allocator };
    defer context.deinit();
    var workspace = std.heap.ArenaAllocator.init(allocator);
    defer workspace.deinit();
    const lifecycle = try inferProjectedLifecycle(semantic, function, &context, workspace.allocator()) orelse return;
    const field = lifecycle.field;
    const name = semantic.text(semantic.declaration(function.declaration).name);
    std.debug.print("projected_lifecycle function={s} field={d} saved_generation_retired=true current_initialized=true\n", .{ name, field });
    const resolved: inference.ResolvedCall = .{
        .callee = function_id,
        .factored_effect = lifecycle.effect,
        .formal_count = 1,
        .observations = &.{.{ .argument = 0, .field = field, .initialized = true }},
    };
    for (semantic.functions.items) |caller| {
        const caller_body = caller.body orelse continue;
        const scope = semantic.blocks.items[@intFromEnum(caller_body)];
        const statements = semantic.node_refs.items[scope.nodes.start..][0..scope.nodes.len];
        for (statements, 0..) |id, ordinal| {
            const node = semantic.node(id).content;
            if (node != .function_call or node.function_call.callee_value != null or node.function_call.callee != function_id) continue;
            const input = semantic.node(node.function_call.input).content;
            if (input != .struct_value_literal or input.struct_value_literal.fields.len != 1) continue;
            const actual = semantic.node(semantic.value_fields.items[input.struct_value_literal.fields.start].value).content;
            if (actual != .binding_use) continue;
            const reference = actual.binding_use;
            var call_workspace = std.heap.ArenaAllocator.init(allocator);
            defer call_workspace.deinit();
            const applied = (inference.inferCallEffect(semantic, caller_body, id, &.{reference}, &.{resolved}, .{
                .extra_slots = 3,
                .exact_referents = &.{reference},
                .observed_backings = &.{.{ .binding = reference, .field = field, .live = @enumFromInt(2), .initialized = @enumFromInt(3) }},
            }, &context, call_workspace.allocator()) catch |err| switch (err) {
                error.UnsupportedTransformerNode, error.UnrepresentedObservation, error.InvalidEvidenceCoordinate => continue,
                else => return err,
            }) orelse continue;
            const initialized = try context.variable(decision.Relation.coordinate(@enumFromInt(3), .input));
            const previous = try context.variable(decision.Relation.coordinate(@enumFromInt(2), .input));
            const after = try context.select(previous, .no, initialized);
            const result = try applied.effect.materialize(&.{ @enumFromInt(0), @enumFromInt(1), @enumFromInt(2), @enumFromInt(3) }, &context, call_workspace.allocator());
            if (try result.returnDomain(&context) != initialized or
                !try applied.effect.establishes(initialized, after, &context)) continue;
            std.debug.print("projected_lifecycle_call caller={s} callee={s} saved_generation_retired=true current_initialized=true\n", .{
                semantic.text(semantic.declaration(caller.declaration).name), name,
            });
            if (ordinal + 2 == statements.len)
                try measureLifecycleThenScalarStore(semantic, caller, statements[ordinal..], reference, field, resolved, &context, call_workspace.allocator());
        }
    }
}

fn measureLifecycleThenScalarStore(
    semantic: *const @import("4_semantics/global/graph.zig").GlobalSemanticGraph,
    caller: @import("4_semantics/global/graph.zig").Function,
    statements: []const @import("4_semantics/global/graph.zig").GlobalNodeId,
    reference: @import("4_semantics/global/graph.zig").GlobalBindingId,
    lifecycle_field: u32,
    resolved: @import("4_semantics/safety/transformer_graph.zig").ResolvedCall,
    context: *@import("4_semantics/safety/decision_transformer.zig").Context,
    arena: std.mem.Allocator,
) !void {
    const inference = @import("4_semantics/safety/transformer_graph.zig");
    const decision = @import("4_semantics/safety/decision_transformer.zig");
    const types = @import("4_semantics/global/types.zig");
    const store = semantic.node(statements[1]).content;
    const field, const rhs = switch (store) {
        .pointer_assignment => |write| blk: {
            const projected = inference.borrowedField(semantic, write.pointer) orelse return;
            if (projected.binding != reference) return;
            break :blk .{ projected.field, write.value };
        },
        .struct_field_store => |write| blk: {
            const base = semantic.node(write.struct_ptr).content;
            if (base != .binding_use or base.binding_use != reference) return;
            break :blk .{ write.field_index, write.value };
        },
        else => return,
    };
    if (field == lifecycle_field) return;
    const expression = semantic.node(rhs);
    if (!types.isBuiltin(semantic, expression.ty orelse return, .UIntNative) or expression.content != .binary_operation) return;
    const add = expression.content.binary_operation;
    const lhs = semantic.node(add.left).content;
    const rhs_value = semantic.node(add.right).content;
    if (add.operator != .addition or lhs != .binding_use or rhs_value != .int_literal or rhs_value.int_literal != 1) return;
    const snapshot = lhs.binding_use;
    if (snapshot == reference) return;
    const inferred = (inference.inferStatementSequence(semantic, caller.body.?, statements, &.{ reference, snapshot }, &.{resolved}, .{
        .extra_slots = 2,
        .exact_referents = &.{reference},
        .observed_backings = &.{.{ .binding = reference, .field = lifecycle_field, .live = @enumFromInt(2), .initialized = @enumFromInt(3) }},
        .unsigned_cells = &.{ .{ .binding = reference, .field = field }, .{ .binding = snapshot } },
    }, context, arena) catch |err| switch (err) {
        error.UnsupportedTransformerNode, error.UnresolvedReferenceTarget, error.InvalidEvidenceCoordinate => return,
        else => return err,
    }) orelse return;
    const footprint = try arena.alloc(@import("4_semantics/safety/guarded_transformer.zig").Slot, inferred.width);
    for (footprint, 0..) |*slot, i| slot.* = @enumFromInt(i);
    const relation = try inferred.effect.materialize(footprint, context, arena);
    const initialized = try context.variable(decision.Relation.coordinate(@enumFromInt(3), .input));
    const saved = try context.variable(decision.Relation.coordinate(@enumFromInt(2), .output));
    const current = try context.variable(decision.Relation.coordinate(@enumFromInt(3), .output));
    if (try relation.returnDomain(context) != initialized) return;
    var expected = try context.select(saved, .no, current);
    var carry: decision.Formula = .yes;
    const width = @as(usize, semantic.target.pointerBytes()) * 8;
    for (0..width) |bit| {
        const entry = try context.variable(decision.Relation.coordinate(@enumFromInt(5 + 2 * bit), .input));
        const output = try context.variable(decision.Relation.coordinate(@enumFromInt(4 + 2 * bit), .output));
        const sum = try context.select(entry, try context.select(carry, .no, .yes), carry);
        const matches = try context.select(output, sum, try context.select(sum, .no, .yes));
        expected = try context.select(matches, expected, .no);
        carry = try context.select(entry, carry, .no);
    }
    if (try context.select(expected, .no, relation.returns) != .no) return;
    std.debug.print("projected_lifecycle_then_scalar_store function={s} field={d} saved_generation_retired=true updated_from_snapshot=true\n", .{
        semantic.text(semantic.declaration(caller.declaration).name), field,
    });
    try measureScalarCapacityGuard(semantic, caller, reference, field, snapshot, inferred, context, arena);
}

fn measureScalarCapacityGuard(
    semantic: *const @import("4_semantics/global/graph.zig").GlobalSemanticGraph,
    caller: @import("4_semantics/global/graph.zig").Function,
    reference: @import("4_semantics/global/graph.zig").GlobalBindingId,
    counter_field: u32,
    snapshot: @import("4_semantics/global/graph.zig").GlobalBindingId,
    suffix: @import("4_semantics/safety/transformer_graph.zig").InferredProduct,
    context: *@import("4_semantics/safety/decision_transformer.zig").Context,
    arena: std.mem.Allocator,
) !void {
    const inference = @import("4_semantics/safety/transformer_graph.zig");
    const decision = @import("4_semantics/safety/decision_transformer.zig");
    const body = semantic.blocks.items[@intFromEnum(caller.body.?)];
    if (body.nodes.len < 2) return;
    const statements = semantic.node_refs.items[body.nodes.start..][0..body.nodes.len];
    const prefix = statements[0..2];
    const declaration = semantic.node(prefix[1]).content;
    if (declaration != .binding_declaration or declaration.binding_declaration != snapshot) return;
    const statement = prefix[0];
    const guard = semantic.node(statement).content;
    if (guard != .if_statement or guard.if_statement.else_block != null) return;
    const condition = semantic.node(guard.if_statement.condition).content;
    if (condition != .comparison or condition.comparison.operator != .greater_than_or_equal) return;
    const lhs = semantic.node(condition.comparison.left).content;
    const rhs = semantic.node(condition.comparison.right).content;
    if (lhs != .struct_field_access or rhs != .struct_field_access or lhs.struct_field_access.field_index != counter_field) return;
    for ([_]@TypeOf(lhs.struct_field_access.value){ lhs.struct_field_access.value, rhs.struct_field_access.value }) |base_id| {
        const base = semantic.node(base_id).content;
        if (base != .dereference) return;
        const receiver = semantic.node(base.dereference.pointer).content;
        if (receiver != .binding_use or receiver.binding_use != reference) return;
    }
    const bound = rhs.struct_field_access.field_index;
    if (bound == counter_field) return;
    const inferred = (inference.inferStatementSequence(semantic, caller.body.?, prefix, &.{ reference, snapshot }, &.{}, .{
        .extra_slots = 2,
        .exact_referents = &.{reference},
        .unsigned_cells = &.{ .{ .binding = reference, .field = counter_field }, .{ .binding = reference, .field = bound }, .{ .binding = snapshot } },
    }, context, arena) catch |err| switch (err) {
        error.UnsupportedTransformerNode, error.UnresolvedReferenceTarget, error.InvalidEvidenceCoordinate => return,
        else => return err,
    }) orelse return;
    const footprint = try arena.alloc(@import("4_semantics/safety/guarded_transformer.zig").Slot, inferred.width);
    for (footprint, 0..) |*slot, index| slot.* = @enumFromInt(index);
    const relation = try inferred.effect.materialize(footprint, context, arena);
    var less: decision.Formula = .no;
    var all_ones: decision.Formula = .yes;
    var same_snapshot: decision.Formula = .yes;
    var incremented: decision.Formula = .yes;
    var saved_index_in_range: decision.Formula = .no;
    var carry: decision.Formula = .yes;
    const mapping = try arena.alloc(@import("4_semantics/safety/guarded_transformer.zig").Slot, suffix.width);
    @memcpy(mapping[0..4], footprint[0..4]);
    const width = @as(usize, semantic.target.pointerBytes()) * 8;
    for (0..width) |bit| {
        const counter = footprint[4 + 3 * bit];
        const snapshot_slot = footprint[6 + 3 * bit];
        mapping[4 + 2 * bit] = counter;
        mapping[5 + 2 * bit] = snapshot_slot;
        const count = try context.variable(decision.Relation.coordinate(counter, .input));
        const capacity = try context.variable(decision.Relation.coordinate(footprint[5 + 3 * bit], .input));
        const saved = try context.variable(decision.Relation.coordinate(snapshot_slot, .output));
        const output = try context.variable(decision.Relation.coordinate(counter, .output));
        const current_counter = try context.variable(decision.Relation.coordinate(counter, .input));
        const observed_index = try context.variable(decision.Relation.coordinate(snapshot_slot, .input));
        saved_index_in_range = try context.select(
            observed_index,
            try context.select(current_counter, saved_index_in_range, .no),
            try context.select(current_counter, .yes, saved_index_in_range),
        );
        const sum = try context.select(count, try context.select(carry, .no, .yes), carry);
        const correct = try context.select(output, sum, try context.select(sum, .no, .yes));
        incremented = try context.select(correct, incremented, .no);
        carry = try context.select(count, carry, .no);
        const same = try context.select(count, saved, try context.select(saved, .no, .yes));
        same_snapshot = try context.select(same, same_snapshot, .no);
        less = try context.select(count, try context.select(capacity, less, .no), try context.select(capacity, .yes, less));
        all_ones = try context.select(count, all_ones, .no);
    }
    if (relation.violates != .no or try relation.returnDomain(context) != less or
        try context.select(less, all_ones, .no) != .no or
        try context.select(same_snapshot, .no, relation.returns) != .no) return;
    std.debug.print("scalar_capacity_guard function={s} counter={d} bound={d} increment_nonwrapping=true snapshot_captured=true\n", .{
        semantic.text(semantic.declaration(caller.declaration).name), counter_field, bound,
    });

    const suffix_effect = try suffix.effect.rebase(mapping, inferred.width, context, arena);
    const combined = try inferred.effect.then(suffix_effect, context, arena);
    const result = try combined.materialize(footprint, context, arena);
    const initialized = try context.variable(decision.Relation.coordinate(@enumFromInt(3), .input));
    const old_live = try context.variable(decision.Relation.coordinate(@enumFromInt(2), .output));
    const current_initialized = try context.variable(decision.Relation.coordinate(@enumFromInt(3), .output));
    const pre = try context.select(less, initialized, .no);
    const faults = try context.select(less, try context.select(initialized, .no, .yes), .no);
    const post = try context.select(old_live, .no, try context.select(current_initialized, incremented, .no));
    if (try result.returnDomain(context) != pre or result.violates != faults or
        try context.select(post, .no, result.returns) != .no) return error.CompiledBookkeepingCompositionMismatch;
    std.debug.print("compiled_bookkeeping_composition function={s} increments_entry_counter=true retires_saved_observation=true\n", .{
        semantic.text(semantic.declaration(caller.declaration).name),
    });

    // Bind the compact transfer only when the actual middle call
    // receives a constructor result forwarding this exact snapshot.
    if (statements.len != 6) return;
    const insertion = semantic.node(statements[3]).content;
    if (insertion != .function_call or insertion.function_call.callee_value != null) return;
    const target = semantic.function(insertion.function_call.callee);
    const indexed = (try measureEstablishedSlotIndex(semantic, target, context, arena)) orelse return;
    const contract = indexed.contract orelse return;
    const args = semantic.node(insertion.function_call.input).content;
    if (args != .struct_value_literal or args.struct_value_literal.assumed_fields.len != 0) return;
    const range = args.struct_value_literal.fields;
    const formal = semantic.binding_refs.items[target.input_bindings.start + indexed.argument];
    const name = semantic.text(semantic.binding(formal).name);
    const actuals = semantic.value_fields.items[range.start..][0..range.len];
    const record = for (actuals) |actual| {
        if (std.mem.eql(u8, semantic.text(actual.name), name)) break actual.value;
    } else return;
    const constructor = semantic.node(statements[2]).content;
    const record_node = semantic.node(record).content;
    if (constructor != .binding_declaration or record_node != .binding_use or
        constructor.binding_declaration != record_node.binding_use) return;
    const forwarded = (try @import("4_semantics/safety/lexical_forwarding.zig").forwardedUnsignedArgument(
        context.allocator,
        semantic,
        caller.body.?,
        statements[3],
        record,
        indexed.field,
    )) orelse return;
    const origin = semantic.node(forwarded).content;
    if (origin != .binding_use or origin.binding_use != snapshot) return;
    const allocation = for (actuals) |actual| {
        if (std.mem.eql(u8, semantic.text(actual.name), "allocation")) break actual.value;
    } else return;
    const backing_projection = inference.borrowedField(semantic, allocation) orelse return;
    if (backing_projection.binding != reference) return;
    const owner = for (actuals) |actual| {
        if (std.mem.eql(u8, semantic.text(actual.name), "value")) break semantic.node(actual.value).content;
    } else return;
    if (owner != .move_value or semantic.node(owner.move_value).content != .binding_use) return;

    // These four coordinates describe the owner's custody and the
    // destination's backing, occupancy and write authority at the cut.
    const storage: [4]@import("4_semantics/safety/guarded_transformer.zig").Slot = .{
        @enumFromInt(inferred.width),     @enumFromInt(inferred.width + 1),
        @enumFromInt(inferred.width + 2), @enumFromInt(inferred.width + 3),
    };
    const transfer = try contract.rebase(&storage, inferred.width + storage.len, context, arena);
    const full = try (try inferred.effect.then(transfer, context, arena)).then(suffix_effect, context, arena);
    const entry_owner = try context.variable(decision.Relation.coordinate(storage[0], .input));
    const entry_backing = try context.variable(decision.Relation.coordinate(storage[1], .input));
    const entry_resident = try context.variable(decision.Relation.coordinate(storage[2], .input));
    const entry_write = try context.variable(decision.Relation.coordinate(storage[3], .input));
    const room_for_owner = try context.select(entry_resident, .no, entry_owner);
    const can_insert = try context.select(entry_backing, try context.select(entry_write, room_for_owner, .no), .no);
    const ready = try context.select(can_insert, initialized, .no);
    const failure = try context.select(less, try context.select(ready, .no, .yes), .no);
    const completed = try context.select(try context.variable(decision.Relation.coordinate(storage[0], .output)), .no, try context.variable(decision.Relation.coordinate(storage[2], .output)));
    const full_post = try context.select(post, completed, .no);
    const full_scope = try std.mem.concat(arena, @TypeOf(storage[0]), &.{ footprint, &storage });
    const full_relation = try full.materialize(full_scope, context, arena);
    if (full_relation.violates != failure or
        try full_relation.returnDomain(context) != try context.select(less, ready, .no) or
        try context.select(full_post, .no, full_relation.returns) != .no)
        return error.CompiledAppendCompositionMismatch;
    const read_guard = try inferElementRangeGuard(semantic, reference, counter_field, backing_projection.field, context, arena) orelse return;
    const read_mapping = try arena.alloc(@TypeOf(storage[0]), read_guard.width);
    @memcpy(read_mapping[0..2], footprint[0..2]);
    for (0..width) |bit| {
        read_mapping[2 + 2 * bit] = footprint[4 + 3 * bit];
        read_mapping[3 + 2 * bit] = footprint[6 + 3 * bit];
    }
    const range_check = try read_guard.effect.rebase(read_mapping, full_scope.len, context, arena);
    if (range_check.violates != .no or try range_check.returnDomain(context) != saved_index_in_range)
        return error.CompiledAppendCompositionMismatch;

    const fresh_read = try context.select(entry_backing, entry_resident, .no);
    const fresh_probe: SafetyProduct = .{ .violates = try context.select(fresh_read, .no, .yes) };
    const with_range_check = try full.then(range_check, context, arena);
    const with_fresh_read = try with_range_check.then(fresh_probe, context, arena);
    if (with_fresh_read.violates != failure or try with_fresh_read.returnDomain(context) != try full.returnDomain(context))
        return error.CompiledAppendCompositionMismatch;

    const saved_view = try context.variable(decision.Relation.coordinate(@enumFromInt(2), .input));
    const saved_probe: SafetyProduct = .{ .violates = try context.select(saved_view, .no, .yes) };
    const with_saved_read = try full.then(saved_probe, context, arena);
    if (with_saved_read.violates != less) return error.CompiledAppendCompositionMismatch;
    std.debug.print("compiled_append_composition function={s} backing_field={d} custody_transferred=true length_incremented=true saved_view_retired=true fresh_read_proved=true saved_read_rejected=true\n", .{
        semantic.text(semantic.declaration(caller.declaration).name), backing_projection.field,
    });
}

fn inferElementRangeGuard(
    semantic: *const @import("4_semantics/global/graph.zig").GlobalSemanticGraph,
    reference: @import("4_semantics/global/graph.zig").GlobalBindingId,
    counter_field: u32,
    backing_field: u32,
    context: *SafetyDecision.Context,
    arena: std.mem.Allocator,
) !?@import("4_semantics/safety/transformer_graph.zig").InferredProduct {
    const inference = @import("4_semantics/safety/transformer_graph.zig");
    const types = @import("4_semantics/global/types.zig");
    const expected = semantic.semanticType(semantic.binding(reference).ty);
    if (expected != .pointer) return null;
    for (semantic.functions.items) |function| {
        const body_id = function.body orelse continue;
        if (function.input_bindings.len != 2 or function.output_bindings.len != 1) continue;
        const output = semantic.binding_refs.items[function.output_bindings.start];
        if (semantic.semanticType(semantic.binding(output).ty) != .pointer) continue;
        const bindings = semantic.binding_refs.items[function.input_bindings.start..][0..2];
        const base = semantic.semanticType(semantic.binding(bindings[0]).ty);
        if (base != .pointer or base.pointer.mutability != .read_only or
            !types.equal(semantic, base.pointer.child, expected.pointer.child) or
            !types.isBuiltin(semantic, semantic.binding(bindings[1]).ty, .UIntNative)) continue;
        const body = semantic.blocks.items[@intFromEnum(body_id)];
        if (body.nodes.len == 0) continue;
        const statement = semantic.node_refs.items[body.nodes.start];
        const guard = semantic.node(statement).content;
        if (guard != .if_statement or guard.if_statement.else_block != null) continue;
        const test_node = semantic.node(guard.if_statement.condition).content;
        if (test_node != .comparison or test_node.comparison.operator != .greater_than_or_equal) continue;
        const query = semantic.node(test_node.comparison.left).content;
        const bound = semantic.node(test_node.comparison.right).content;
        if (query != .binding_use or query.binding_use != bindings[1] or
            bound != .struct_field_access or bound.struct_field_access.field_index != counter_field) continue;
        const record = semantic.node(bound.struct_field_access.value).content;
        if (record != .dereference) continue;
        const pointer = semantic.node(record.dereference.pointer).content;
        if (pointer != .binding_use or pointer.binding_use != bindings[0]) continue;
        const result = (inference.inferStatementSequence(semantic, body_id, &.{statement}, bindings, &.{}, .{
            .exact_referents = bindings[0..1],
            .unsigned_cells = &.{ .{ .binding = bindings[0], .field = counter_field }, .{ .binding = bindings[1] } },
        }, context, arena) catch |err| switch (err) {
            error.UnsupportedTransformerNode, error.InvalidEvidenceCoordinate, error.UnresolvedReferenceTarget => continue,
            else => return err,
        }) orelse continue;
        const statements = semantic.node_refs.items[body.nodes.start..][0..body.nodes.len];
        const assignment = semantic.node(statements[statements.len - 1]).content;
        if (assignment != .assignment or assignment.assignment.binding != output) continue;
        const mutable = inference.readReferenceBase(semantic, assignment.assignment.value) orelse continue;
        const acquisition = inference.slotAcquisition(semantic, body_id, statements[statements.len - 1], mutable) orelse continue;
        if (!acquisition.uninterrupted) continue;
        const allocation = inference.borrowedField(semantic, acquisition.allocation) orelse continue;
        if (allocation.binding != bindings[0] or allocation.field != backing_field) continue;
        const slot_index = semantic.node(acquisition.index).content;
        if (slot_index != .struct_field_access) continue;
        const actual_index = (try @import("4_semantics/safety/lexical_forwarding.zig").forwardedUnsignedArgument(
            context.allocator,
            semantic,
            body_id,
            acquisition.index_evaluation,
            slot_index.struct_field_access.value,
            slot_index.struct_field_access.field_index,
        )) orelse continue;
        const selected = semantic.node(actual_index).content;
        if (selected != .binding_use or selected.binding_use != bindings[1]) continue;
        std.debug.print("compiled_element_range_guard function={s} acquisition_index_matches=true read_only_result=true\n", .{semantic.text(semantic.declaration(function.declaration).name)});
        return result;
    }
    return null;
}

fn measureDecisionCustody(
    semantic: *const @import("4_semantics/global/graph.zig").GlobalSemanticGraph,
    function: @import("4_semantics/global/graph.zig").Function,
    owned_types: []const @import("4_semantics/global/graph.zig").GlobalTypeId,
    allocator: std.mem.Allocator,
) !void {
    const types = @import("4_semantics/global/types.zig");
    const inference = @import("4_semantics/safety/transformer_graph.zig");
    const decision = @import("4_semantics/safety/decision_transformer.zig");
    if (function.flags.is_once or function.flags.is_c_abi or
        function.input.len == 0 or function.input.len > 2 or function.output.len > 1 or
        function.input_bindings.len != function.input.len or function.output_bindings.len != function.output.len) return;
    const inputs = semantic.binding_refs.items[function.input_bindings.start..][0..function.input.len];
    const outputs = semantic.binding_refs.items[function.output_bindings.start..][0..function.output.len];
    const source_type = semantic.binding(inputs[0]).ty;
    var custody = [3]@TypeOf(inputs[0]){ inputs[0], undefined, undefined };
    var owners: usize = 1;
    for (inputs[1..]) |binding| {
        const input_type = semantic.binding(binding).ty;
        if (!types.equal(semantic, source_type, input_type)) {
            const shape = semantic.semanticType(input_type);
            if (shape == .builtin and shape.builtin == .Bool) continue;
            return;
        }
        custody[owners] = binding;
        owners += 1;
    }
    for (outputs) |binding| {
        if (!types.equal(semantic, source_type, semantic.binding(binding).ty)) return;
        custody[owners] = binding;
        owners += 1;
    }
    for (owned_types) |ty| {
        if (types.equal(semantic, source_type, ty)) break;
    } else return;
    const bindings = try std.mem.concat(allocator, @TypeOf(inputs[0]), &.{ inputs, outputs });
    defer allocator.free(bindings);
    var context: decision.Context = .{ .allocator = allocator };
    defer context.deinit();
    const inferred = inference.inferWithEvidence(semantic, function.body.?, bindings, &.{}, .{
        .custody = custody[0..owners],
    }, &context, .{}) catch |err| switch (err) {
        error.UnsupportedTransformerNode, error.MissingCallTransformer, error.UnresolvedReferenceTarget, error.MissingVirtualReceiver, error.MissingCoordinate, error.InvalidEvidenceCoordinate, error.UnprovedSeparation => return,
        else => return err,
    };
    const relation = inferred orelse return;
    const name = semantic.text(semantic.declaration(function.declaration).name);
    if (inputs.len == 2) {
        std.debug.print("decision_custody function={s} allocated_decision_nodes={d} retained_decision_nodes={d}\n", .{
            name, context.nodes.count(), try relation.reachableNodeCount(&context, allocator),
        });
        printDecisionRows(relation, &context, name, bindings.len);
        return;
    }
    if (function.output.len == 0) {
        const slot = @import("4_semantics/safety/guarded_transformer.zig").Slot;
        const source_slot: slot = @enumFromInt(0);
        const owned = try context.variable(source_slot);
        const expected = try decision.Relation.fromTransformer(.{
            .returns = owned,
            .violates = try context.select(owned, .no, .yes),
            .writes = &.{.{ .slot = source_slot, .value = .no }},
        }, &.{source_slot}, &context);
        std.debug.print("decision_custody function={s} exact_consumption={}\n", .{ name, std.meta.eql(expected, relation) });
        return;
    }
    const expected = try decision.Relation.moveCustody(@enumFromInt(0), @enumFromInt(1), .yes, &.{
        @enumFromInt(0), @enumFromInt(1),
    }, &context);
    std.debug.print("decision_custody function={s} exact_move={}\n", .{ name, std.meta.eql(expected, relation) });
}

fn measureDecisionOutcomes(
    semantic: *const @import("4_semantics/global/graph.zig").GlobalSemanticGraph,
    id: @import("4_semantics/global/graph.zig").GlobalFunctionId,
    function: @import("4_semantics/global/graph.zig").Function,
    allocator: std.mem.Allocator,
    group: *std.ArrayList(@import("4_semantics/safety/transformer_graph.zig").GroupMember),
    frame_allocator: std.mem.Allocator,
) !void {
    const graph = @import("4_semantics/global/graph.zig");
    const types = @import("4_semantics/global/types.zig");
    const decision = @import("4_semantics/safety/decision_transformer.zig");
    const inference = @import("4_semantics/safety/transformer_graph.zig");
    const inputs = function.input_bindings;
    const outputs = function.output_bindings;
    if (inputs.len != function.input.len or outputs.len != function.output.len) return;
    const incoming = semantic.binding_refs.items[inputs.start..][0..inputs.len];
    const outgoing = semantic.binding_refs.items[outputs.start..][0..outputs.len];
    if (try inference.GroupMember.fromFunction(semantic, id, frame_allocator)) |member| {
        try group.append(allocator, member);
        return;
    }
    for (incoming) |binding| {
        if (!types.isBuiltin(semantic, semantic.binding(binding).ty, .Bool)) return;
    }
    var has_choice = false;
    for (outgoing) |binding| {
        const ty = semantic.binding(binding).ty;
        if (types.variants(semantic, ty)) |variants| {
            if (variants.len != 2) return;
            for (semantic.variants.items[variants.start..][0..variants.len]) |variant| {
                if (variant.payload_type != null) return;
            }
            has_choice = true;
        } else {
            const shape = semantic.semanticType(ty);
            if (shape != .builtin or shape.builtin != .Bool) return;
        }
    }
    if (!has_choice) return;
    const bindings = try std.mem.concat(allocator, graph.GlobalBindingId, &.{ incoming, outgoing });
    defer allocator.free(bindings);
    var context: decision.Context = .{ .allocator = allocator };
    defer context.deinit();
    const name = semantic.text(semantic.declaration(function.declaration).name);
    const relation = inference.infer(semantic, function.body.?, bindings, &context, .{}) catch |err| switch (err) {
        error.UnsupportedTransformerNode, error.MissingCallTransformer, error.UnresolvedReferenceTarget, error.MissingVirtualReceiver => {
            std.debug.print("decision_outcomes function={s} unsupported={s}\n", .{ name, @errorName(err) });
            return;
        },
        else => return err,
    };
    if (relation) |result| {
        var reads_old_output = false;
        for (outgoing, incoming.len..) |_, index| {
            reads_old_output = reads_old_output or try result.readsEntry(@enumFromInt(index), &context, allocator);
        }
        std.debug.print("decision_outcomes function={s} returns={} possible_violation={} reads_old_output={}\n", .{
            name, result.returns != .no, result.violates != .no, reads_old_output,
        });
        printDecisionRows(result, &context, name, bindings.len);
    }
}

fn printDecisionRows(
    relation: @import("4_semantics/safety/decision_transformer.zig").Relation,
    context: *const @import("4_semantics/safety/decision_transformer.zig").Context,
    name: []const u8,
    cells: usize,
) void {
    if (cells <= 6) {
        const Valuation = struct {
            entry: usize,
            exit: usize,

            pub fn read(self: @This(), slot: @import("4_semantics/safety/guarded_transformer.zig").Slot) bool {
                const coordinate = @import("4_semantics/safety/decision_transformer.zig").Relation.decodeCoordinate(slot);
                const bits = if (coordinate.phase == .output) self.exit else self.entry;
                return bits & (@as(usize, 1) << @as(std.math.Log2Int(usize), @intCast(@intFromEnum(coordinate.slot)))) != 0;
            }
        };
        const count = @as(usize, 1) << @as(u3, @intCast(cells));
        for (0..count) |entry| {
            var returns: u64 = 0;
            for (0..count) |exit| {
                if (context.evaluate(relation.returns, Valuation{ .entry = entry, .exit = exit }))
                    returns |= @as(u64, 1) << @as(u6, @intCast(exit));
            }
            const violates = context.evaluate(relation.violates, Valuation{ .entry = entry, .exit = 0 });
            std.debug.print("decision_outcome_row function={s} entry={d} returns={x} violates={}\n", .{ name, entry, returns, violates });
        }
    }
}

fn measureObservationCalls(
    semantic: *const @import("4_semantics/global/graph.zig").GlobalSemanticGraph,
    body: @import("4_semantics/global/graph.zig").GlobalBlockId,
    allocator: std.mem.Allocator,
) !void {
    const observations = @import("4_semantics/safety/loop_observation.zig");
    const ordered = @import("4_semantics/safety/ordered_observation.zig");
    const graph = @import("4_semantics/global/graph.zig");
    const statements = semantic.blocks.items[@intFromEnum(body)].nodes;
    const nodes = semantic.node_refs.items[statements.start..][0..statements.len];
    for (nodes, 0..) |id, call_index| {
        const node = semantic.node(id).content;
        if (node != .function_call or node.function_call.callee_value != null) continue;
        const invocation = node.function_call;
        const replacement = try ordered.lowerReplacement(semantic, invocation.callee, allocator) orelse continue;
        const destruction = replacement.lifetime;
        const arguments = semantic.node(invocation.input).content;
        if (arguments != .struct_value_literal or arguments.struct_value_literal.assumed_fields.len != 0) continue;
        const fields = arguments.struct_value_literal.fields;
        if (fields.len == 0 or fields.len > 2) continue;
        const actuals = semantic.value_fields.items[fields.start..][0..fields.len];
        const formals = semantic.function(invocation.callee).input;
        if (formals.len != fields.len) continue;
        const names = semantic.fields.items[formals.start..][0..formals.len];
        const actual = ordered.namedActual(semantic, actuals, names[0].name) orelse continue;
        const owner = try ordered.argumentPlace(semantic, actual, allocator) orelse continue;
        if (fields.len == 2) {
            const snapshot_actual = ordered.namedActual(semantic, actuals, names[1].name) orelse continue;
            const snapshot = try ordered.argumentPlace(semantic, snapshot_actual, allocator) orelse continue;
            const overlap = replacementOverlap(semantic, owner, snapshot);
            const entry: observations.ReplacementState = .{
                .selected = .{ .current_live = true },
                .saved = .{ .current_live = true },
                .destination_owns = true,
                .write_allowed = true,
            };
            var interpreted: ordered.Interpretation = .{ .entry = entry, .overlap = overlap };
            if (!try ordered.interpretReplacement(semantic, invocation.callee, allocator, &interpreted))
                return error.ReplacementInterpretationUnsupported;
            const exit = replacement.transfer.apply(overlap, entry);
            if (!std.meta.eql(exit, interpreted.entry)) return error.ReplacementInterpretationMismatch;
            std.debug.print("replacement_call overlap={s} requires_disjoint={} accepted={}\n", .{
                @tagName(overlap), replacement.transfer.requires_disjoint, exit != null,
            });
            continue;
        }
        for (nodes, 0..) |candidate, read_index| {
            const statement = semantic.node(candidate).content;
            if (statement != .if_statement) continue;
            const condition = semantic.node(statement.if_statement.condition).content;
            if (condition != .comparison) continue;
            for ([_]graph.GlobalNodeId{ condition.comparison.left, condition.comparison.right }) |operand| {
                const pointer = observationComparisonPointer(semantic, operand) orelse continue;
                const saved = try ordered.argumentPlace(semantic, pointer, allocator) orelse continue;
                const check: ordered.Summary = .{ .reads = &.{1} };
                const projected = if (call_index < read_index)
                    try destruction.then(check, allocator)
                else
                    try check.then(destruction, allocator);
                var result: [2]@import("4_semantics/safety/loop_observation.zig").Observation = undefined;
                const accepted = projected.apply(semantic, &.{
                    .{ .storage = owner, .observation = .{ .current_live = true } },
                    .{ .storage = saved, .observation = .{ .current_live = true } },
                }, &result);
                const actual_node = semantic.node(actual).content;
                const read_pointer = semantic.node(pointer).content;
                const selected = actual_node == .binding_use and read_pointer == .binding_use and
                    actual_node.binding_use == read_pointer.binding_use;
                const overlap = replacementOverlap(semantic, owner, saved);
                const entry: observations.ReplacementState = .{
                    .selected = .{ .current_live = true },
                    .saved = .{ .current_live = true },
                    .destination_owns = true,
                    .write_allowed = true,
                };
                const read_after = call_index < read_index;
                const accepts_with_commit = replacement.transfer.allowsRead(overlap, selected, read_after, entry);
                var interpreted: ordered.Interpretation = .{ .entry = entry, .overlap = overlap };
                if (!read_after and !observations.ReplacementSummary.read(selected, entry)) interpreted.entry = null;
                const expected_exit = if (interpreted.entry) |input| replacement.transfer.apply(overlap, input) else null;
                if (!try ordered.interpretReplacement(semantic, invocation.callee, allocator, &interpreted))
                    return error.ReplacementInterpretationUnsupported;
                const accepts_direct = if (interpreted.entry) |exit|
                    !read_after or observations.ReplacementSummary.read(selected, exit)
                else
                    false;
                if (!std.meta.eql(expected_exit, interpreted.entry) or accepts_direct != accepts_with_commit)
                    return error.ReplacementInterpretationMismatch;
                std.debug.print("replacement_projection selected_access={} accepted={} direct={} summary_statements={d} direct_statements={d} summary_bytes={d}\n", .{
                    selected,                                 accepts_with_commit, accepts_direct, replacement.statements, interpreted.statements,
                    @sizeOf(observations.ReplacementSummary),
                });
                std.debug.print("observation_projection callee={d} read_after_call={} accepted={}\n", .{
                    @intFromEnum(invocation.callee), call_index < read_index, accepted,
                });
            }
        }
    }
}

fn replacementOverlap(
    semantic: *const @import("4_semantics/global/graph.zig").GlobalSemanticGraph,
    owner: @import("4_semantics/safety/facts.zig").Place,
    snapshot: @import("4_semantics/safety/facts.zig").Place,
) @import("4_semantics/safety/loop_observation.zig").ReplacementSummary.Overlap {
    const ordered = @import("4_semantics/safety/ordered_observation.zig");
    return if (ordered.invalidation(semantic, owner, snapshot)) |effect| switch (effect) {
        .may_retire => .possible,
        .retire => .covered,
        else => unreachable,
    } else .disjoint;
}

fn observationComparisonPointer(
    semantic: *const @import("4_semantics/global/graph.zig").GlobalSemanticGraph,
    node: @import("4_semantics/global/graph.zig").GlobalNodeId,
) ?@import("4_semantics/global/graph.zig").GlobalNodeId {
    return switch (semantic.node(node).content) {
        .dereference => |read| read.pointer,
        .struct_field_access => |field| observationComparisonPointer(semantic, field.value),
        .comparison => |comparison| observationComparisonPointer(semantic, comparison.left) orelse
            observationComparisonPointer(semantic, comparison.right),
        else => null,
    };
}

pub fn main(init: std.process.Init) !void {
    var allocator = init.arena.allocator();
    const args = try init.minimal.args.toSlice(allocator);
    if (args.len < 2 or args.len > 4) {
        std.debug.print("Usage: zig build benchmark-frontend -- <module-directory> [iterations|--safety-footprint|--finite-graph] [frontend-jobs]\n", .{});
        return error.InvalidArguments;
    }
    const experiment: ?SafetyExperiment = if (args.len < 3)
        null
    else if (std.mem.eql(u8, args[2], "--safety-footprint"))
        .footprint
    else if (std.mem.eql(u8, args[2], "--finite-graph"))
        .finite_graph
    else
        null;
    const iterations = if (args.len >= 3 and experiment == null) try std.fmt.parseInt(usize, args[2], 10) else 10;
    if (iterations == 0) return error.InvalidArguments;
    const policy: @import("0_commands/frontend_jobs.zig").Jobs = if (args.len == 4) try @import("0_commands/frontend_jobs.zig").Jobs.parse(args[3]) else .auto;
    const jobs = policy.resolve();
    std.debug.print("Frontend jobs: {d}\n", .{jobs});
    const dir = try std.fs.path.resolve(allocator, &.{args[1]});
    const files = try sf.collectModule(&allocator, init.io, "core", dir);
    if (experiment) |mode| return measureSafety(init.io, allocator, files.items, jobs, mode);
    var local: ?usize = null;
    var imported: ?usize = null;
    var core: ?usize = null;
    for (files.items, 0..) |file, index| {
        if (file.origin == .bundled_core) {
            if (core == null) core = index;
        } else if (std.mem.eql(u8, std.fs.path.dirname(file.path) orelse ".", dir)) {
            if (local == null) local = index;
        } else if (imported == null) imported = index;
    }
    var cold = ModuleCache.init(std.heap.page_allocator, .{});
    defer cold.deinit();
    const sample = try measure(init.io, files.items, &cold, null, 0, jobs);
    std.debug.print("Cold session: {d:.3} ms, {d} modules, {d:.2} MiB retained\n", .{
        milliseconds(sample.total, 1),                                cold.entries.items.len,
        @as(f64, @floatFromInt(cold.retained_bytes)) / (1024 * 1024),
    });
    std.debug.print("scenario,mode,frontend_ms,tokenizing_ms,syntaxing_ms,module_ms,global_ms,safety_ms,hits,misses,retained_MiB\n", .{});
    for ([_][]const u8{ "unchanged", "local_edit", "import_edit", "core_edit" }, [_]?usize{ null, local, imported, core }, 0..) |name, edit, index| {
        if (index != 0 and edit == null) continue;
        try benchmark(init.io, files.items, name, edit, iterations, false, jobs);
        try benchmark(init.io, files.items, name, edit, iterations, true, jobs);
    }
}
