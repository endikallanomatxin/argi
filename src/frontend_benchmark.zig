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
const SafetyExperiment = enum { footprint, transformers, effect_dags };

fn measureSafety(io: std.Io, allocator: std.mem.Allocator, files: []const sf.SourceFile, jobs: usize, experiment: SafetyExperiment, effects_allocator: std.mem.Allocator) !void {
    var diagnostics = try diag.Diagnostics.init(&allocator, files);
    defer diagnostics.deinit();
    const AllocationCounter = @import("1_base/profile.zig").AllocationCounter;
    var requested_bytes: u64 = 0;
    var live_bytes: AllocationCounter.LiveBytes = .{};
    var counter: AllocationCounter = .{
        .child = allocator,
        .requested_bytes = &requested_bytes,
        .live = &live_bytes,
    };
    var pipeline = frontend.FrontendPipeline.init(allocator, io, &diagnostics, .{
        .module_jobs = jobs,
        .safety_allocator = counter.allocator(),
    });
    defer pipeline.deinit();
    const start = std.Io.Timestamp.now(io, .boot).nanoseconds;
    const checked = if (pipeline.semantizeGlobalFiles(files)) |_| true else |err| blk: {
        try diagnostics.dump();
        if (err != error.Reported or pipeline.safety_ctx == null) return err;
        break :blk false;
    };
    const graph = &pipeline.global_graph.?;
    std.debug.print("baseline_checked={any}\nbaseline_frontend_us={d}\nbaseline_safety_us={d}\nbaseline_safety_requested_bytes={d}\nbaseline_safety_peak_live_bytes={d}\n", .{
        checked,
        @divTrunc(std.Io.Timestamp.now(io, .boot).nanoseconds - start, 1000),
        pipeline.safety_ns / 1000,
        requested_bytes,
        live_bytes.peak,
    });
    switch (experiment) {
        .transformers => return measureTransformers(io, allocator, &pipeline),
        .effect_dags => return measureEffectDags(io, effects_allocator, &pipeline),
        .footprint => {},
    }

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

const SafetyDecision = @import("4_semantics/safety/decision_transformer.zig");

fn measureEffectDags(io: std.Io, allocator: std.mem.Allocator, pipeline: *const frontend.FrontendPipeline) !void {
    const Graph = @import("4_semantics/global/graph.zig");
    const Reduced = @import("4_semantics/safety/relocation_effects.zig").ReducedRelocations;
    const AllocationCounter = @import("1_base/profile.zig").AllocationCounter;
    var requested: u64 = 0;
    var live: AllocationCounter.LiveBytes = .{};
    var counter: AllocationCounter = .{ .child = allocator, .requested_bytes = &requested, .live = &live };
    var publisher = Reduced.Publisher.init(counter.allocator(), &pipeline.global_graph.?);
    defer publisher.deinit();
    var failures: std.StringHashMapUnmanaged(usize) = .empty;
    defer failures.deinit(allocator);
    const graph = &pipeline.global_graph.?;
    var inferred: usize = 0;
    var unsupported: usize = 0;
    var alternatives: usize = 0;
    var nodes: usize = 0;
    var maximum_nodes: usize = 0;
    var elapsed: i96 = 0;
    for (graph.functions.items, 0..) |function, index| {
        const id: Graph.GlobalFunctionId = @enumFromInt(index);
        if (pipeline.global_unit) |unit| if (!unit.contains(id)) continue;
        if (function.body == null or function.safety_primitive != .none) continue;
        const start = std.Io.Clock.awake.now(io);
        const result = publisher.inferFlow(id);
        elapsed += start.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds();
        const publication = result catch |err| {
            const reason = Reduced.unsupportedFlow(err) orelse {
                std.debug.print("effect_dag_error function={s} id={d} reason={s}\n", .{
                    graph.text(graph.declarationSourceName(function.declaration)), index, @errorName(err),
                });
                return err;
            };
            const entry = try failures.getOrPutValue(allocator, @errorName(reason), 0);
            entry.value_ptr.* += 1;
            unsupported += 1;
            continue;
        };
        inferred += 1;
        alternatives += publication.effects.effects.items.len;
        for (publication.effects.effects.items) |effect| {
            nodes += effect.nodes.items.len;
            maximum_nodes = @max(maximum_nodes, effect.nodes.items.len);
        }
    }
    std.debug.print("effect_dag_coverage inferred={d} unsupported={d} alternatives={d} nodes={d} max_nodes={d} inference_us={d} requested_bytes={d} peak_live_bytes={d}\n", .{
        inferred, unsupported, alternatives, nodes, maximum_nodes, @divTrunc(elapsed, 1000), requested, live.peak,
    });
    var reasons = failures.iterator();
    while (reasons.next()) |reason| {
        std.debug.print("effect_dag_unsupported reason={s} count={d}\n", .{ reason.key_ptr.*, reason.value_ptr.* });
    }
}

fn measureTransformers(io: std.Io, allocator: std.mem.Allocator, pipeline: *const frontend.FrontendPipeline) !void {
    const inference = @import("4_semantics/safety/transformer_graph.zig");
    const graph = &pipeline.global_graph.?;
    var requested_bytes: u64 = 0;
    const AllocationCounter = @import("1_base/profile.zig").AllocationCounter;
    var live_bytes: AllocationCounter.LiveBytes = .{};
    var allocations: AllocationCounter = .{
        .child = allocator,
        .requested_bytes = &requested_bytes,
        .live = &live_bytes,
    };
    var context: SafetyDecision.Context = .{ .allocator = allocations.allocator() };
    defer context.deinit();
    var storage = std.heap.ArenaAllocator.init(context.allocator);
    defer storage.deinit();
    var session: inference.ProcedureSummaries = .{ .semantic = graph, .context = &context, .arena = storage.allocator() };
    defer session.deinit();

    const start = std.Io.Clock.awake.now(io);
    var inferred: usize = 0;
    var unsupported: usize = 0;
    var returning: usize = 0;
    var always_violates: usize = 0;
    var conditional_violations: usize = 0;
    var inference_ns: i96 = 0;
    for (graph.functions.items, 0..) |function, index| {
        const id: @import("4_semantics/global/graph.zig").GlobalFunctionId = @enumFromInt(index);
        if (pipeline.global_unit) |unit| if (!unit.contains(id)) continue;
        if (function.body == null or function.safety_primitive != .none) continue;
        const name = graph.text(graph.declarationSourceName(function.declaration));
        const inference_start = std.Io.Clock.awake.now(io);
        const attempt = session.infer(id);
        inference_ns += inference_start.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds();
        const summary = attempt catch |err| switch (err) {
            error.MissingCallTransformer,
            error.MissingCoordinate,
            error.MissingVirtualReceiver,
            error.UnprovedSeparation,
            error.UnrepresentedObservation,
            error.UnrepresentedStorageCapability,
            error.UnresolvedReferenceTarget,
            error.UnsupportedTransformerNode,
            => {
                unsupported += 1;
                std.debug.print("transformer_unsupported function={s} id={d} reason={s}\n", .{ name, index, @errorName(err) });
                continue;
            },
            else => return err,
        };
        if (summary == null) {
            unsupported += 1;
            std.debug.print("transformer_unsupported function={s} id={d} reason=no_summary\n", .{ name, index });
            continue;
        }
        const effect = summary.?.effect;
        const normal = effect.hasNormalReturn();
        inferred += 1;
        returning += @intFromBool(normal);
        always_violates += @intFromBool(effect.violates == .yes);
        conditional_violations += @intFromBool(effect.violates != .yes and effect.violates != .no);
        std.debug.print("transformer_inferred function={s} id={d} result={} normal_return={} violations={s}\n", .{
            name, index, summary.?.result_type != null or summary.?.opaque_outputs.len != 0, normal,
            switch (effect.violates) {
                .no => "none",
                .yes => "all",
                else => "conditional",
            },
        });
    }
    std.debug.print("transformer_coverage inferred={d} unsupported={d} returning={d} always_violates={d} conditional_violations={d} inference_us={d} wall_us={d} requested_bytes={d} peak_live_bytes={d} interned_nodes={d}\n", .{
        inferred,
        unsupported,
        returning,
        always_violates,
        conditional_violations,
        @divTrunc(inference_ns, 1000),
        @divTrunc(start.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds(), 1000),
        requested_bytes,
        live_bytes.peak,
        context.nodes.count(),
    });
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

pub fn main(init: std.process.Init) !void {
    var allocator = init.arena.allocator();
    const args = try init.minimal.args.toSlice(allocator);
    if (args.len < 2 or args.len > 4) {
        std.debug.print("Usage: zig build benchmark-frontend -- <module-directory> [iterations|--safety-footprint|--transformers|--effect-dags] [frontend-jobs]\n", .{});
        return error.InvalidArguments;
    }
    const experiment: ?SafetyExperiment = if (args.len < 3)
        null
    else if (std.mem.eql(u8, args[2], "--safety-footprint"))
        .footprint
    else if (std.mem.eql(u8, args[2], "--transformers"))
        .transformers
    else if (std.mem.eql(u8, args[2], "--effect-dags"))
        .effect_dags
    else
        null;
    const iterations = if (args.len >= 3 and experiment == null) try std.fmt.parseInt(usize, args[2], 10) else 10;
    if (iterations == 0) return error.InvalidArguments;
    const policy: @import("0_commands/frontend_jobs.zig").Jobs = if (args.len == 4) try @import("0_commands/frontend_jobs.zig").Jobs.parse(args[3]) else .auto;
    const jobs = policy.resolve();
    std.debug.print("Frontend jobs: {d}\n", .{jobs});
    const dir = try std.fs.path.resolve(allocator, &.{args[1]});
    const files = try sf.collectModule(&allocator, init.io, "core", dir);
    if (experiment) |mode| return measureSafety(init.io, allocator, files.items, jobs, mode, init.gpa);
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
