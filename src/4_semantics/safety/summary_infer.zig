const standard_contracts = @import("../global/standard_contracts.zig");
const std = @import("std");
const profile = @import("../../1_base/profile.zig");
const graph_mod = @import("../global/graph.zig");
const types = @import("../global/types.zig");
const primitives = @import("../primitives/schema.zig");
const facts = @import("facts.zig");
const summaries = @import("summaries.zig");
const value_state = @import("value_state.zig");
const outcome_selectors = @import("outcome_selectors.zig");
const contracts = @import("contracts.zig");
const cleanup_activation = @import("cleanup_activation.zig");
const primitive_transfer = @import("../primitives/registry.zig");

/// Symbolic SafetySummary inference over the compact GlobalSG.
///
/// This is the indexed counterpart of the old checker's `inferBlock` /
/// `inferExpression` layer. Runtime validation must not be used to discover
/// recursive effects: this pass describes outputs in terms of function inputs
/// and lets `summaries.Engine` iterate callers/SCCs to a fixed point.
const relocation_semantics = @import("relocation_semantics.zig");

pub const Infer = struct {
    pub const BodyOutputAlternative = struct {
        output_index: u32,
        source: facts.InputPath,
    };
    const LocalMutationProjection = struct {
        binding: graph_mod.GlobalBindingId,
        path: []const facts.Projection,
        candidates: []const graph_mod.GlobalNodeId,
    };

    cancellation: @import("../../1_base/cancellation.zig").Token = .{},
    cache: ?*const @import("summary_cache.zig").Store = null,
    cache_reused: std.AutoHashMapUnmanaged(graph_mod.GlobalFunctionId, void) = .empty,
    unit: ?*const @import("../global/reachability.zig").FunctionSet = null,
    cleanup: ?*const cleanup_activation.Activation = null,
    cleanup_activations: std.AutoHashMap(graph_mod.GlobalFunctionId, cleanup_activation.Activation),
    profile_io: ?std.Io = null,
    output_ns: u64 = 0,
    required_live_ns: u64 = 0,
    // Both requirement scans share control-flow and cleanup traversal. Their
    // obligations remain separate so metadata access does not read elements.
    collecting_opaque_requirements: bool = false,
    // Collected during the ordinary requirement walk, sharing its selected
    // cleanup and completed-call traversal. Authority is not a liveness fact.
    access_sink: ?*AccessEffects = null,
    reading_access_targets: bool = false,
    post_state_function: ?graph_mod.GlobalFunctionId = null,
    post_state_ns: u64 = 0,
    outcome_ns: u64 = 0,
    opaque_ns: u64 = 0,
    capability_ns: u64 = 0,
    capability_flow_ns: u64 = 0,
    guards_ns: u64 = 0,
    unbound_opaque_dependencies: facts.ValueEffect = .{},
    opaque_relocation_sink: ?*std.array_list.Managed(facts.InputPath) = null,
    opaque_empty_seen: bool = false,
    inferring_completions: bool = false,
    virtual_summary_ns: u64 = 0,
    evaluations: u64 = 0,
    summary_changes: u64 = 0,
    allocator: std.mem.Allocator,
    // Persistent effects and cached descriptors are independent of the
    // current evaluation's disposable fact arena and the engine's tables.
    effect_publisher: ?@import("relocation_effects.zig").ReducedRelocations.Publisher = null,
    invalidation_projection: ?relocation_semantics.PostState = null,
    relocation_projection: ?[2]relocation_semantics.PostState = null,
    storage_allocator: std.mem.Allocator,
    scratch_allocator: ?std.mem.Allocator = null,
    graph: *const graph_mod.GlobalSemanticGraph,
    engine: *summaries.Engine,
    evaluated_values: ?*EvaluatedValues = null,
    bindings: std.AutoHashMap(graph_mod.GlobalBindingId, *const facts.ValueEffect),
    place_bindings: std.AutoHashMap(graph_mod.GlobalBindingId, []const facts.InputPath),
    // May-targets retain earlier aliases even after sequential reassignment.
    // Final value provenance alone cannot describe accesses earlier in a body.
    access_place_bindings: std.AutoHashMap(graph_mod.GlobalBindingId, []const facts.InputPath),
    module_bindings: std.AutoHashMap(graph_mod.GlobalBindingId, void),
    local_address_bindings: std.AutoHashMap(graph_mod.GlobalBindingId, []const graph_mod.GlobalNodeId),
    local_mutation_candidates: std.AutoHashMap(graph_mod.GlobalBindingId, []const graph_mod.GlobalNodeId),
    local_mutation_projections: std.array_list.Managed(LocalMutationProjection),
    addressed_outputs: std.AutoHashMap(graph_mod.GlobalBindingId, void),
    virtual_summaries: std.AutoHashMap(graph_mod.GlobalVirtualRegistryId, facts.SafetySummary),
    domain_invalidations: std.array_list.Managed(facts.InputDomain),
    requested_selectors: std.AutoHashMap(graph_mod.GlobalFunctionId, []const outcome_selectors.Selector),
    selected_outcome: ?struct { output_index: u32, parent_variants: []const u32 = &.{}, variant_index: u32, binding: graph_mod.GlobalBindingId } = null,
    forwarded_outcome: ?outcome_selectors.Selector = null,
    forwarded_leaf_selected: bool = false,
    selected_forward: ?struct { call: graph_mod.GlobalNodeId, selector: outcome_selectors.Selector } = null,
    selected_forward_applied: bool = false,

    post_domain_sink: ?*std.array_list.Managed(facts.InputDomain) = null,
    observation_sink: ?*std.array_list.Managed(facts.InputPath) = null,
    observation_conflict_sink: ?*std.array_list.Managed(facts.StorageObservationConflict) = null,
    extra_capture_observations: std.array_list.Managed(facts.InputPath),
    extra_capture_conflicts: std.array_list.Managed(facts.StorageObservationConflict),
    body_alias_conflicts: std.AutoHashMapUnmanaged(graph_mod.GlobalFunctionId, []const facts.StorageObservationConflict) = .empty,
    body_output_alternatives: std.AutoHashMapUnmanaged(graph_mod.GlobalFunctionId, []const BodyOutputAlternative) = .empty,
    collecting_capture_sources: bool = false,
    suppressed_observation: ?graph_mod.GlobalNodeId = null,
    loop_post_effects: ?*LoopTransfersFor(InputPostStateFlow) = null,
    loop_capability_effects: ?*LoopTransfersFor(CapabilityFlow) = null,
    replacement_storage: ?struct { cleanup: graph_mod.GlobalAutoDeinitId, write: graph_mod.GlobalNodeId, targets: []const facts.InputPath, reference_slots: []const facts.InputPath } = null,

    const ForwardOrigin = struct {
        call: graph_mod.GlobalNodeId,
        // A multi-output call is a result record until one field is selected.
        output_index: ?u32 = 0,
        parent_variants: []const u32 = &.{},
    };

    const AccessEffects = struct {
        inputs: std.array_list.Managed(facts.InputAccess),
        globals: std.array_list.Managed(facts.GlobalAccess),
        unknown: bool = false,
        has_loops: bool = false,
        unstable_targets: bool = false,
        reference_writes: bool = false,
        transfers: std.array_list.Managed(facts.InputPath),
        retired_owners: std.array_list.Managed(facts.InputPath),
        unresolved_transfer: bool = false,
        deferred_virtual: std.array_list.Managed(facts.InputAccess),
        deferred_virtual_only_call: bool = false,

        fn init(allocator: std.mem.Allocator) AccessEffects {
            return .{
                .inputs = .init(allocator),
                .globals = .init(allocator),
                .transfers = .init(allocator),
                .retired_owners = .init(allocator),
                .deferred_virtual = .init(allocator),
            };
        }

        fn deinit(self: *AccessEffects) void {
            self.inputs.deinit();
            self.globals.deinit();
            self.transfers.deinit();
            self.retired_owners.deinit();
            self.deferred_virtual.deinit();
        }

        fn addInput(self: *AccessEffects, target: facts.InputPath, mode: facts.AccessMode) !void {
            return self.addBackingInput(target, mode, false, false);
        }

        fn addBackingInput(self: *AccessEffects, target: facts.InputPath, mode: facts.AccessMode, backing: bool, numeric_write: bool) !void {
            for (self.inputs.items) |*existing| if (existing.virtual_method == null and existing.backing == backing and summaries.inputPathEql(existing.target, target)) {
                if (mode == .write) {
                    existing.numeric_backing_write = numeric_write and (existing.mode == .read or existing.numeric_backing_write);
                    existing.mode = .write;
                }
                return;
            };
            try self.inputs.append(.{ .target = target, .mode = mode, .backing = backing, .numeric_backing_write = numeric_write });
        }

        fn addGlobal(self: *AccessEffects, binding: u32, mode: facts.AccessMode) !void {
            for (self.globals.items) |*existing| if (existing.binding == binding) {
                if (mode == .write) existing.mode = .write;
                return;
            };
            try self.globals.append(.{ .binding = binding, .mode = mode });
        }

        fn addVirtualAccess(self: *AccessEffects, access: facts.InputAccess) !void {
            for (self.inputs.items) |existing| {
                if (existing.sameVirtualSelection(access)) return;
            }
            try self.inputs.append(access);
        }

        fn deferVirtualAccess(self: *AccessEffects, access: facts.InputAccess, only_call: bool) !void {
            self.deferred_virtual_only_call = self.deferred_virtual.items.len == 0 and only_call;
            try self.deferred_virtual.append(access);
        }

        fn closeVirtualAccess(self: *AccessEffects) !void {
            if (self.deferred_virtual.items.len == 0) return;
            // Without ordered effects, any potential change to reference
            // slots can invalidate an entry-relative descriptor selection.
            if (!self.deferred_virtual_only_call and (self.has_loops or self.unstable_targets or self.reference_writes)) {
                self.unknown = true;
            } else {
                for (self.deferred_virtual.items) |access| try self.addVirtualAccess(access);
            }
        }
    };

    pub fn init(
        allocator: std.mem.Allocator,
        graph: *const graph_mod.GlobalSemanticGraph,
        engine: *summaries.Engine,
    ) Infer {
        return .{
            .requested_selectors = .init(allocator),
            .cleanup_activations = .init(allocator),
            .allocator = allocator,
            .storage_allocator = allocator,
            .graph = graph,
            .engine = engine,
            .bindings = std.AutoHashMap(graph_mod.GlobalBindingId, *const facts.ValueEffect).init(allocator),
            .place_bindings = std.AutoHashMap(graph_mod.GlobalBindingId, []const facts.InputPath).init(allocator),
            .access_place_bindings = .init(allocator),
            .module_bindings = .init(allocator),
            .local_address_bindings = std.AutoHashMap(graph_mod.GlobalBindingId, []const graph_mod.GlobalNodeId).init(allocator),
            .local_mutation_candidates = std.AutoHashMap(graph_mod.GlobalBindingId, []const graph_mod.GlobalNodeId).init(allocator),
            .local_mutation_projections = .init(allocator),
            .addressed_outputs = std.AutoHashMap(graph_mod.GlobalBindingId, void).init(allocator),
            .virtual_summaries = std.AutoHashMap(graph_mod.GlobalVirtualRegistryId, facts.SafetySummary).init(allocator),
            .domain_invalidations = std.array_list.Managed(facts.InputDomain).init(allocator),
            .extra_capture_observations = std.array_list.Managed(facts.InputPath).init(allocator),
            .extra_capture_conflicts = std.array_list.Managed(facts.StorageObservationConflict).init(allocator),
        };
    }

    pub fn deinit(self: *Infer) void {
        if (self.effect_publisher) |*publisher| publisher.deinit();
        var activations = self.cleanup_activations.valueIterator();
        while (activations.next()) |activation| activation.deinit();
        self.cleanup_activations.deinit();
        self.requested_selectors.deinit();
        self.cache_reused.deinit(self.allocator);
        self.bindings.deinit();
        self.place_bindings.deinit();
        self.access_place_bindings.deinit();
        self.module_bindings.deinit();
        self.local_address_bindings.deinit();
        self.local_mutation_candidates.deinit();
        self.local_mutation_projections.deinit();
        self.addressed_outputs.deinit();
        self.virtual_summaries.deinit();
        self.domain_invalidations.deinit();
        self.extra_capture_observations.deinit();
        self.extra_capture_conflicts.deinit();
        self.body_alias_conflicts.deinit(self.allocator);
        self.body_output_alternatives.deinit(self.allocator);
    }

    pub const DeclaredAccess = union(enum) { known: []const facts.InputAccess, failure: []const u8 };

    pub fn declaredFunctionAccess(self: *Infer, id: graph_mod.GlobalFunctionId) !DeclaredAccess {
        const function = self.graph.function(id);
        const bounds = function.declared_access orelse return error.MissingDeclaredAccess;
        const module = self.graph.moduleForDeclaration(function.declaration) orelse return .{ .failure = "native access contract has no owning module" };
        var accesses: std.ArrayList(facts.InputAccess) = .empty;
        for (bounds) |bound| {
            const resolved = try @import("../global/access_contracts.zig").resolveGlobal(self.allocator, self.graph, @intFromEnum(module), function.input, bound);
            switch (resolved) {
                .failure => |message| return .{ .failure = message },
                .bound => |selected| {
                    const access = try contracts.accessFromDeclaration(self.allocator, selected);
                    const path = access.target;
                    if (function.body == null) for (path.projections) |projection| {
                        if (projection == .dereference)
                            return .{ .failure = "native access bounds cannot follow stored references; pass a direct reference instead" };
                    };
                    if (selected.write) {
                        const ty = (try @import("access_bounds.zig").selectedType(self.graph, function, path)).ty;
                        const kind = self.graph.semanticType(ty);
                        if (self.typeContainsPointer(ty) or (kind == .builtin and kind.builtin == .Any))
                            return .{ .failure = "native write bounds require reference-free storage; they cannot establish new reference provenance" };
                    }
                    try accesses.append(self.allocator, access);
                },
            }
        }
        return .{ .known = try accesses.toOwnedSlice(self.allocator) };
    }

    /// Infer every SafetySummary dimension until reverse dependencies are stable:
    /// outputs, pointer/opaque-content requirements, input/outcome post-states,
    /// and opaque effects.
    /// Reading a previous output approximation records a dependency, including
    /// the function's own approximation. Virtual effects come from fixed contracts,
    /// independently of implementation reachability and conformance checks.
    pub fn inferSafetySummariesFixedPoint(self: *Infer) !void {
        try self.cancellation.check();
        if (self.cache) |cache| if (cache.graph != self.graph) return error.ForeignSafetySummaryCache;
        self.engine.retain_dependencies = self.cache != null;
        self.module_bindings.clearRetainingCapacity();
        for (self.graph.roots.items) |root| switch (self.graph.node(root).content) {
            .binding_declaration => |binding| try self.module_bindings.put(binding, {}),
            else => {},
        };
        var functions = std.array_list.Managed(graph_mod.GlobalFunctionId).init(self.allocator);
        defer functions.deinit();

        for (self.graph.functions.items, 0..) |function, raw| {
            const id: graph_mod.GlobalFunctionId = @enumFromInt(@as(u32, @intCast(raw)));
            if (self.unit) |unit| if (!unit.contains(id)) continue;
            if (!self.engine.summaries.contains(id)) {
                const outputs = try self.allocator.alloc(facts.ValueEffect, function.output_bindings.len);
                @memset(outputs, .{});
                if (function.flags.is_c_abi and !function.flags.has_declared_body and outputs.len == 1) {
                    const ty = self.graph.fields.items[function.output.start].ty;
                    outputs[0] = try @import("foreign_result.zig").value(facts.ValueEffect, self.allocator, self.graph, ty);
                }
                try self.engine.summaries.put(id, .{ .outputs = outputs });
            }
            if (function.body == null or function.safety_primitive != .none) {
                const summary = self.engine.summaries.getPtr(id).?;
                summary.unknown_access = true;
                summary.input_accesses = &.{};
                summary.required_live_inputs = &.{};
            }
            if (function.safety_primitive != .none) {
                const primitive = primitive_transfer.forPrimitive(function.safety_primitive);
                const summary = self.engine.summaries.getPtr(id).?;
                summary.required_live_inputs = primitive.required_live_inputs;
                if (summary.outputs.len == 1) {
                    if (primitive.value == .allocation_slot) {
                        // Slot establishment has no call-local fresh result.
                        // Publish the same input-relative effect as direct calls.
                        summary.outputs = &.{primitive_transfer.AllocationSlotTransfer.effect};
                    } else if (self.primitiveReferenceRelation(function)) |relation| {
                        const outputs = try self.allocator.dupe(facts.ValueEffect, summary.outputs);
                        outputs[0].reference_relation = relation;
                        summary.outputs = outputs;
                    }
                }
                if (primitive_transfer.memoryAccesses(function.safety_primitive)) |accesses| {
                    const inputs = try self.allocator.alloc(facts.InputAccess, accesses.len);
                    for (accesses, inputs) |access, *target| target.* = .{
                        .target = .{
                            .input_index = access.input,
                            .projections = switch (access.region) {
                                .direct => &.{},
                                .allocation_backing => primitive_transfer.AllocationSlotTransfer.observation.source.projections,
                            },
                        },
                        .mode = if (access.write) .write else .read,
                        .backing = access.region == .allocation_backing,
                    };
                    summary.input_accesses = inputs;
                    summary.unknown_access = false;
                }
            }
            if (function.body == null and function.declared_access != null) {
                switch (try self.declaredFunctionAccess(id)) {
                    .known => |accesses| {
                        const summary = self.engine.summaries.getPtr(id).?;
                        summary.input_accesses = accesses;
                        summary.unknown_access = false;
                        var required = std.array_list.Managed(facts.InputPath).init(self.allocator);
                        for (accesses) |access| try appendInputPath(&required, .{ .input_index = access.target.input_index });
                        summary.required_live_inputs = try required.toOwnedSlice();
                    },
                    .failure => {}, // Remains unknown; Safety reports the declaration.
                }
            }
            if (function.flags.has_foreign_capability) {
                // Authorization must remain live even for imports whose other
                // storage effects are unknown. Callers compose this requirement
                // through the same summary dependency paths as dereferences.
                const summary = self.engine.summaries.getPtr(id).?;
                summary.required_live_inputs = try std.mem.concat(self.allocator, facts.InputPath, &.{ summary.required_live_inputs, &.{.{ .input_index = function.input.len - 1 }} });
            }
            if (function.safety_primitive == .trusted_opaque_drop) {
                self.engine.summaries.getPtr(id).?.required_opaque_inputs = try self.oneInputPath(0, &.{});
            }
            // These declarations retain their initial summary. Primitive
            // transfers are instantiated at calls with call-site identities;
            // extern declarations cannot infer effects from a missing body.
            if (function.body != null and function.safety_primitive == .none)
                try functions.append(id);
        }
        // All dimensions read callee approximations through summaryFor. The
        // engine records those reads and the read of our own prior outputs,
        // so a change schedules every observer, including recursive callers.
        // Concrete summaries need enough selectors to prove their declarations.
        // These hints select precision only; they never infer virtual effects
        // from concrete implementations or depend on their final summaries.
        for (self.graph.contract_safety_conformances.items) |proof| {
            if (self.unit) |unit| if (!unit.requiresConformance(self.graph, proof)) continue;
            try self.requestContractSelectors(proof.method, proof.contract);
        }
        for (self.graph.virtualizes.items, 0..) |virtualize, raw| {
            if (self.unit) |unit| if (!unit.virtualizes.contains(@enumFromInt(raw))) continue;
            for (self.graph.virtual_registry_refs.items[virtualize.safety_methods.start..][0..virtualize.safety_methods.len], 0..) |registry_id, index| {
                const declared = self.graph.virtual_registries.items[@intFromEnum(registry_id)].safety_contract orelse continue;
                try self.requestContractSelectors(self.graph.function_refs.items[virtualize.methods.start + index], declared);
            }
        }
        const order = try @import("../global/reachability.zig").dependencyOrder(self.allocator, self.graph, functions.items);
        defer self.allocator.free(order);
        if (self.cache) |cache| self.cache_reused = try cache.restore(self.engine, &self.requested_selectors);
        for (order) |function| if (!self.cache_reused.contains(function)) try self.engine.seed(&.{function});
        try self.resumeInference();
    }

    pub fn resumeInference(self: *Infer) !void {
        while (self.engine.nextDirty()) |function| {
            try self.cancellation.check();
            _ = self.cache_reused.remove(function);
            self.evaluations += 1;
            self.engine.beginInference(function);
            const next = self.inferPublishedFunction(function) catch |err| {
                self.engine.current = null;
                return err;
            };
            try self.engine.endInference();
            if (try self.engine.updateSummary(function, next)) self.summary_changes += 1;
        }
    }

    pub fn addBodyAliasConflicts(self: *Infer, function: graph_mod.GlobalFunctionId, conflicts: []const facts.StorageObservationConflict) !void {
        if (conflicts.len == 0) return;
        const stored = try self.storage_allocator.dupe(facts.StorageObservationConflict, conflicts);
        try self.body_alias_conflicts.put(self.allocator, function, stored);
        const summary = self.engine.summaries.get(function) orelse return error.MissingSafetySummary;
        const next = try self.withAliasConflicts(summary, stored, self.storage_allocator);
        if (try self.engine.updateSummary(function, next)) {
            _ = self.cache_reused.remove(function);
            self.summary_changes += 1;
        }
    }

    pub fn addBodyOutputAlternatives(self: *Infer, function: graph_mod.GlobalFunctionId, alternatives: []const BodyOutputAlternative) !bool {
        const previous = self.body_output_alternatives.get(function) orelse &.{};
        var joined = std.array_list.Managed(BodyOutputAlternative).init(self.storage_allocator);
        try joined.appendSlice(previous);
        for (alternatives) |alternative| {
            const found = for (joined.items) |entry| {
                if (entry.output_index == alternative.output_index and self.inputPathEqual(entry.source, alternative.source)) break true;
            } else false;
            if (found) continue;
            var stored = alternative;
            stored.source.projections = try self.storage_allocator.dupe(facts.Projection, alternative.source.projections);
            try joined.append(stored);
        }
        if (joined.items.len == previous.len) {
            joined.deinit();
            return false;
        }
        try self.body_output_alternatives.put(self.allocator, function, try joined.toOwnedSlice());
        try self.engine.seed(&.{function});
        return true;
    }

    fn withBodyOutputAlternatives(self: *Infer, summary: facts.SafetySummary, alternatives: []const BodyOutputAlternative) anyerror!facts.SafetySummary {
        var result = summary;
        const outputs = try self.allocator.dupe(facts.ValueEffect, summary.outputs);
        for (alternatives) |alternative| {
            if (alternative.output_index >= outputs.len) continue;
            const source = try self.inputValueEffect(alternative.source.input_index, alternative.source.projections);
            outputs[alternative.output_index] = try self.joinStorageAlternatives(null, outputs[alternative.output_index], source);
        }
        result.outputs = outputs;
        const guards = try self.allocator.dupe(facts.GuardedSafetyEffects, summary.guarded_effects);
        for (guards) |*guard| {
            const effects = try self.allocator.create(facts.SafetySummary);
            effects.* = try self.withBodyOutputAlternatives(guard.effects.*, alternatives);
            guard.effects = effects;
        }
        result.guarded_effects = guards;
        return result;
    }

    fn withAliasConflicts(self: *Infer, summary: facts.SafetySummary, conflicts: []const facts.StorageObservationConflict, allocator: std.mem.Allocator) anyerror!facts.SafetySummary {
        if (conflicts.len == 0) return summary;
        var result = summary;
        var joined: std.ArrayList(facts.StorageObservationConflict) = .empty;
        try joined.appendSlice(allocator, summary.storage_observation_conflicts);
        for (conflicts) |conflict| {
            const found = for (joined.items) |previous| {
                if (previous.kind == conflict.kind and previous.captures_reachable == conflict.captures_reachable and
                    self.inputPathEqual(previous.incompatible, conflict.incompatible) and self.inputPathEqual(previous.observed, conflict.observed)) break true;
            } else false;
            if (!found) try joined.append(allocator, conflict);
        }
        result.storage_observation_conflicts = try joined.toOwnedSlice(allocator);
        const guards = try allocator.dupe(facts.GuardedSafetyEffects, summary.guarded_effects);
        for (guards) |*guard| {
            const effects = try allocator.create(facts.SafetySummary);
            effects.* = try self.withAliasConflicts(guard.effects.*, conflicts, allocator);
            guard.effects = effects;
        }
        result.guarded_effects = guards;
        return result;
    }

    pub fn virtualSummary(
        self: *Infer,
        registry_id: graph_mod.GlobalVirtualRegistryId,
    ) !?facts.SafetySummary {
        const start = profile.timestamp(self.profile_io);
        defer profile.accumulate(self.profile_io, start, &self.virtual_summary_ns);
        try self.engine.observeVirtual(registry_id);
        if (self.virtual_summaries.get(registry_id)) |summary| return summary;
        const registry = self.graph.virtual_registries.items[@intFromEnum(registry_id)];
        if (registry.contract_input_count == null) return error.MissingVirtualSafetyContract;
        const declared = registry.safety_contract orelse return error.MissingVirtualSafetyContract;
        // Cached virtual effects outlive the current function evaluation.
        const temporary = self.allocator;
        self.allocator = self.storage_allocator;
        defer self.allocator = temporary;
        // Only the declaration and fixed signature determine virtual effects.
        // Concrete bodies are checked separately for conformance.
        const contract = try contracts.fromDeclaration(self.allocator, declared);
        const result = if (contract.general_conditions)
            try self.generalVirtualSummary(registry_id, contract)
        else
            try self.outcomeVirtualSummary(registry_id, contract);
        try self.virtual_summaries.put(registry_id, result);
        return result;
    }

    fn outcomeVirtualSummary(self: *Infer, registry_id: graph_mod.GlobalVirtualRegistryId, contract: contracts.Contract) !facts.SafetySummary {
        const registry = self.graph.virtual_registries.items[@intFromEnum(registry_id)];
        var result = try self.contractEffects(registry_id, contract);
        if (contract.outcomes.len == 0) return result;
        const outputs = result.outputs;
        var conditional = std.array_list.Managed(facts.OutcomePostStates).init(self.allocator);
        // Every variant gets a record, including preservation alternatives.
        // Effect guards describe inputs independently of output payload facts.
        var wanted = std.array_list.Managed(outcome_selectors.Selector).init(self.allocator);
        defer wanted.deinit();
        for (contract.outcomes) |outcome| try wanted.append(.{ .output_index = outcome.output_index, .parent_variants = outcome.parent_variants, .variant_index = outcome.variant_index });
        for (outputs, 0..) |_, output_index| {
            var guarded_generation = false;
            for (contract.outcomes) |outcome| if (outcome.output_index == output_index and (outcome.effects.invalidates.len != 0 or outcome.effects.invalidated_domains.len != 0 or outcome.effects.consumed_inputs.len != 0 or outcome.effects.relocations.len != 0 or outcome.effects.emptied_inputs.len != 0 or outcome.effects.completed_executions.len != 0)) {
                guarded_generation = true;
                break;
            };
            if (!guarded_generation) continue;
            const output_ty = registry.contract_output_type orelse continue;
            const fields = types.fields(self.graph, output_ty) orelse continue;
            const ty = self.graph.fields.items[fields.start + @as(u32, @intCast(output_index))].ty;
            for (try outcome_selectors.partition(self.allocator, self.graph, @intCast(output_index), ty, wanted.items)) |selector| {
                const effects = contracts.effectsForSelector(contract, selector);
                var states = std.array_list.Managed(facts.PlacePostState).init(self.allocator);
                try self.appendContractPostStates(&states, effects);
                try conditional.append(.{ .output_index = selector.output_index, .parent_variants = selector.parent_variants, .variant_index = selector.variant_index, .input_post_states = try states.toOwnedSlice(), .invalidated_domains = effects.invalidated_domains, .opaque_storage_empties = effects.emptied_inputs, .completed_executions = effects.completed_executions });
            }
        }
        var fallback_states = std.array_list.Managed(facts.PlacePostState).init(self.allocator);
        try fallback_states.appendSlice(result.input_post_states);
        var fallback_domains = std.array_list.Managed(facts.InputDomain).init(self.allocator);
        try fallback_domains.appendSlice(result.invalidated_domains);
        for (conditional.items) |outcome| {
            for (outcome.input_post_states) |post| {
                if (self.findInputPostState(fallback_states.items, post.target) == null) {
                    var fallback = post;
                    if (fallback.initializedness == .deinitialized or fallback.initializedness == .moved or fallback.requires_available_destination) fallback.setInitializationFacts(.fromLegacy(.maybe_initialized));
                    try fallback_states.append(fallback);
                }
            }
            for (outcome.invalidated_domains) |domain| try appendDomain(&fallback_domains, domain);
        }
        result.input_post_states = try fallback_states.toOwnedSlice();
        result.invalidated_domains = try fallback_domains.toOwnedSlice();
        result.outcome_post_states = try conditional.toOwnedSlice();
        return result;
    }

    fn generalVirtualSummary(self: *Infer, registry_id: graph_mod.GlobalVirtualRegistryId, contract: contracts.Contract) !facts.SafetySummary {
        var result = try self.contractEffects(registry_id, try contracts.possibleEffects(self.allocator, contract));
        const guarded = try self.allocator.alloc(facts.GuardedSafetyEffects, contract.guarded_effects.len);
        for (contract.guarded_effects, guarded) |clause, *target| {
            const effects = try self.allocator.create(facts.SafetySummary);
            effects.* = try self.contractEffects(registry_id, try contracts.effectsUnderConditions(self.allocator, contract, clause.conditions));
            target.* = .{ .conditions = clause.conditions, .effects = effects };
        }
        result.guarded_effects = guarded;
        return result;
    }

    fn contractEffects(self: *Infer, registry_id: graph_mod.GlobalVirtualRegistryId, contract: contracts.Contract) !facts.SafetySummary {
        const registry = self.graph.virtual_registries.items[@intFromEnum(registry_id)];
        const output_ty = registry.contract_output_type orelse return error.InvalidContractOutput;
        const fields = types.fields(self.graph, output_ty) orelse return error.InvalidContractOutput;
        if (fields.len != contract.outputs.len) return error.InvalidContractOutput;
        const outputs = try self.allocator.alloc(facts.ValueEffect, contract.outputs.len);
        for (contract.outputs, outputs, 0..) |allowed, *output, index| {
            output.* = try @import("contract_outputs.zig").build(self.allocator, self.graph, self.graph.fields.items[fields.start + index].ty, allowed, @as(usize, @truncate(std.hash.Wyhash.hash(@intFromEnum(registry_id), std.mem.asBytes(&index)))));
            output.* = try self.bindVirtualReceiverValues(output.*, registry.receiver_input_index);
        }
        var required: std.ArrayList(facts.InputPath) = .empty;
        for (0..registry.contract_input_count orelse return error.InvalidContractInput) |index| {
            var destination = false;
            for (contract.relocations) |relocation| if (relocation.destination.input_index == index) {
                destination = true;
                break;
            };
            for (contract.outcomes) |outcome| for (outcome.effects.relocations) |relocation| {
                if (relocation.destination.input_index == index) destination = true;
            };
            if (!destination) try required.append(self.allocator, .{ .input_index = @intCast(index) });
        }
        var states = std.array_list.Managed(facts.PlacePostState).init(self.allocator);
        try self.appendContractPostStates(&states, contract);
        var retained: std.ArrayList(facts.OpaqueStorageEffect) = .empty;
        for (contract.retained_inputs) |retention| {
            try states.append(.{ .target = retention.input, .initializedness = .initialized, .opaque_ownership = .conditional, .opaque_storage = retention.storage });
            try retained.append(self.allocator, .{ .storage = retention.storage, .hidden_dependencies = .{ .input_dependencies = try self.allocator.dupe(facts.InputDependency, &.{.{ .path = retention.input, .transfers_ownership = true }}) } });
        }
        const virtual_arguments = @import("../global/virtual_arguments.zig");
        const captured = [_]u32{registry.receiver_input_index};
        var access_bounds: std.ArrayList(facts.InputAccess) = .empty;
        for (contract.access_bounds) |bound| {
            var access = bound;
            if (virtual_arguments.sourceForInput(access.target.input_index, &captured) == .capture) {
                if (access.target.storage_domain != null) {
                    try access_bounds.append(self.allocator, .{ .target = .{ .input_index = registry.receiver_input_index, .storage_domain = @import("access_bounds.zig").receiver_domain }, .mode = .read });
                } else access.target.storage_domain = @import("access_bounds.zig").receiver_domain;
            }
            try access_bounds.append(self.allocator, access);
        }
        const required_paths = try required.toOwnedSlice(self.allocator);
        return .{ .unknown_access = !contract.bounded_access, .input_accesses = try access_bounds.toOwnedSlice(self.allocator), .outputs = outputs, .required_live_inputs = required_paths, .storage_observations = required_paths, .input_post_states = try states.toOwnedSlice(), .invalidated_domains = contract.invalidated_domains, .opaque_storage_empties = contract.emptied_inputs, .completed_executions = contract.completed_executions, .opaque_storage_effects = try retained.toOwnedSlice(self.allocator) };
    }

    fn relocationProjection(self: *Infer) ![2]relocation_semantics.PostState {
        if (self.relocation_projection == null)
            self.relocation_projection = try relocation_semantics.projectPostStates(self.storage_allocator);
        return self.relocation_projection.?;
    }

    fn relocationSourcePost(self: *Infer, source: facts.InputPath) !facts.PlacePostState {
        const post = (try self.relocationProjection())[0];
        // Moving a place implicitly retires its generation at this boundary.
        if (post.occupied or post.custody_input != null or !post.renews_generation)
            return error.InvalidRelocationEffect;
        return .{ .target = source, .initializedness = .moved };
    }

    fn relocationDestinationPost(self: *Infer, source: facts.InputPath, destination: facts.InputPath) !facts.PlacePostState {
        const post = (try self.relocationProjection())[1];
        // Destination refresh is supplied by the legacy initialization path.
        if (!post.occupied or post.renews_generation) return error.InvalidRelocationEffect;
        const inputs = [2]facts.InputPath{ source, destination };
        const custody_input = post.custody_input orelse return error.InvalidRelocationEffect;
        return .{
            .target = destination,
            .initializedness = .initialized,
            .value = try self.inputPlaceValueEffect(inputs[custody_input]),
            .requires_available_destination = true,
            .refreshes_storage_generation = true,
        };
    }

    fn appendContractPostStates(self: *Infer, states: *std.array_list.Managed(facts.PlacePostState), contract: contracts.Contract) !void {
        if (contract.invalidates.len != 0) {
            if (self.invalidation_projection == null)
                self.invalidation_projection = try relocation_semantics.projectInvalidation(self.storage_allocator);
            const post = self.invalidation_projection.?;
            for (contract.invalidates) |path| try states.append(.{
                .target = path,
                .initializedness = .initialized,
                .refreshes_storage_generation = post.renews_generation,
            });
        }
        for (contract.consumed_inputs) |path| try states.append(.{ .target = path, .initializedness = .deinitialized, .ends_previous_roots = true });
        for (contract.relocations) |relocation| {
            try states.append(try self.relocationSourcePost(relocation.source));
            try states.append(try self.relocationDestinationPost(relocation.source, relocation.destination));
        }
    }

    fn requestContractSelectors(self: *Infer, method: graph_mod.GlobalFunctionId, declared: primitives.MethodSafetyContract) !void {
        if (declared.outcomes.len == 0 or declared.general_conditions) return;
        const contract = try contracts.fromDeclaration(self.allocator, declared);
        var wanted = std.array_list.Managed(outcome_selectors.Selector).init(self.allocator);
        try wanted.appendSlice(self.requested_selectors.get(method) orelse &.{});
        for (contract.outcomes) |outcome| {
            if (outcome.effects.invalidates.len == 0 and outcome.effects.invalidated_domains.len == 0 and outcome.effects.consumed_inputs.len == 0 and outcome.effects.relocations.len == 0 and outcome.effects.emptied_inputs.len == 0 and outcome.effects.completed_executions.len == 0) continue;
            const selector = outcome_selectors.Selector{ .output_index = outcome.output_index, .parent_variants = outcome.parent_variants, .variant_index = outcome.variant_index };
            var duplicate = false;
            for (wanted.items) |existing| if (existing.output_index == selector.output_index and existing.variant_index == selector.variant_index and std.mem.eql(u32, existing.parent_variants, selector.parent_variants)) {
                duplicate = true;
                break;
            };
            if (!duplicate) try wanted.append(selector);
        }
        try self.requested_selectors.put(method, try wanted.toOwnedSlice());
    }

    /// Stable lexical definitions preserve the identity of one returned call.
    /// Select that call before visiting its effects; never undo a joined caller
    /// state when a later binding use reveals its tag. Subsequent calls and
    /// writes still contribute their ordinary effects in source order.
    fn forwardOrigin(self: *Infer, value: graph_mod.GlobalNodeId, parents: []const u32, seen: *std.array_list.Managed(graph_mod.GlobalBindingId)) anyerror!?ForwardOrigin {
        return switch (self.graph.node(value).content) {
            .function_call => |call| .{ .call = value, .output_index = if (self.graph.function(call.callee).output.len == 1) 0 else null, .parent_variants = parents },
            .virtual_call => |id| blk: {
                const call = self.graph.virtual_calls.items[@intFromEnum(id)];
                const contract = self.graph.virtual_registries.items[@intFromEnum(call.safety_methods)].safety_contract orelse break :blk null;
                break :blk .{ .call = value, .output_index = if (contract.output_count == 1) 0 else null, .parent_variants = parents };
            },
            .struct_field_access => |field| blk: {
                var origin = try self.forwardOrigin(field.value, parents, seen) orelse break :blk null;
                // Only the call's result record selects an output. A field
                // inside a returned value does not inherit its discriminant.
                if (origin.output_index != null or origin.parent_variants.len != parents.len) break :blk null;
                origin.output_index = field.field_index;
                break :blk origin;
            },
            .binding_use => |binding| blk: {
                if (std.mem.indexOfScalar(graph_mod.GlobalBindingId, seen.items, binding) != null) break :blk null;
                const initialization = if (self.cleanup) |cleanup| cleanup.stableInitializer(binding) else null;
                try seen.append(binding);
                break :blk if (initialization) |initializer| try self.forwardOrigin(initializer, parents, seen) else null;
            },
            .move_value, .denied_implicit_copy => |child| try self.forwardOrigin(child, parents, seen),
            .choice_literal => |literal| if (literal.payload) |payload|
                try self.forwardOrigin(payload, try std.mem.concat(self.allocator, u32, &.{ parents, &.{self.variantIndex(literal.choice_type, literal.variant) orelse return null} }), seen)
            else
                null,
            else => null,
        };
    }

    fn expressionForwardOrigin(self: *Infer, value: graph_mod.GlobalNodeId) !?ForwardOrigin {
        var seen = std.array_list.Managed(graph_mod.GlobalBindingId).init(self.allocator);
        defer seen.deinit();
        return self.forwardOrigin(value, &.{}, &seen);
    }

    fn selectForwardedCall(self: *Infer, function: graph_mod.GlobalFunctionId, block_id: graph_mod.GlobalBlockId) anyerror!void {
        const selected = self.selected_outcome orelse return;
        if (self.addressed_outputs.contains(selected.binding) or self.cleanup == null or !self.cleanup.?.canForward(selected.binding)) return;
        const block = self.graph.blocks.items[@intFromEnum(block_id)];
        for (self.graph.node_refs.items[block.nodes.start..][0..block.nodes.len]) |id| switch (self.graph.node(id).content) {
            .assignment => |assignment| {
                if (assignment.binding != selected.binding) continue;
                const origin = try self.expressionForwardOrigin(assignment.value) orelse continue;
                const origin_output = origin.output_index orelse continue;
                if (origin.parent_variants.len > selected.parent_variants.len or
                    !std.mem.eql(u32, origin.parent_variants, selected.parent_variants[0..origin.parent_variants.len])) continue;
                self.selected_forward = .{ .call = origin.call, .selector = .{
                    .output_index = origin_output,
                    .parent_variants = selected.parent_variants[origin.parent_variants.len..],
                    .variant_index = selected.variant_index,
                } };
            },
            .if_statement => |statement| {
                try self.selectForwardedCall(function, statement.then_block);
                if (statement.else_block) |child| try self.selectForwardedCall(function, child);
            },
            .switch_statement => |id_switch| {
                const statement = self.graph.switches.items[@intFromEnum(id_switch)];
                for (self.graph.switch_cases.items[statement.cases.start..][0..statement.cases.len]) |case| try self.selectForwardedCall(function, case.body);
                if (statement.default_block) |child| try self.selectForwardedCall(function, child);
            },
            .code_block, .value_sequence, .replacement => |child| try self.selectForwardedCall(function, child),
            else => {},
        };
    }

    fn knownOutcome(self: *Infer, effect: facts.ValueEffect, parents: []const u32) anyerror!struct { mismatch: bool = false, variant: ?u32 = null } {
        var current = effect;
        for (parents) |parent| {
            const known = current.known_choice_variant orelse return .{};
            if (known != parent) return .{ .mismatch = true };
            var payload: ?facts.ValueEffect = null;
            for (current.variants) |variant| if (variant.index == parent) {
                payload = variant.value.*;
                break;
            };
            current = payload orelse return .{};
        }
        _ = self;
        return .{ .variant = current.known_choice_variant };
    }

    fn forwardingSelectors(self: *Infer, function: graph_mod.GlobalFunctionId, block_id: graph_mod.GlobalBlockId, wanted: *std.array_list.Managed(outcome_selectors.Selector)) anyerror!void {
        const block = self.graph.blocks.items[@intFromEnum(block_id)];
        for (self.graph.node_refs.items[block.nodes.start..][0..block.nodes.len]) |id| switch (self.graph.node(id).content) {
            .assignment => |assignment| if (self.outputIndex(function, assignment.binding)) |index| {
                try self.forwardingExpressionSelectors(assignment.value, @intCast(index), &.{}, wanted);
            },
            .if_statement => |statement| {
                try self.forwardingSelectors(function, statement.then_block, wanted);
                if (statement.else_block) |child| try self.forwardingSelectors(function, child, wanted);
            },
            .while_statement => |statement| try self.forwardingSelectors(function, statement.body, wanted),
            .for_statement => |statement| try self.forwardingSelectors(function, statement.body, wanted),
            .switch_statement => |switch_id| {
                const statement = self.graph.switches.items[@intFromEnum(switch_id)];
                for (self.graph.switch_cases.items[statement.cases.start..][0..statement.cases.len]) |case| try self.forwardingSelectors(function, case.body, wanted);
                if (statement.default_block) |child| try self.forwardingSelectors(function, child, wanted);
            },
            .code_block, .value_sequence, .replacement => |child| try self.forwardingSelectors(function, child, wanted),
            else => {},
        };
    }

    fn forwardingExpressionSelectors(self: *Infer, value: graph_mod.GlobalNodeId, output_index: u32, parents: []const u32, wanted: *std.array_list.Managed(outcome_selectors.Selector)) anyerror!void {
        const origin = try self.expressionForwardOrigin(value) orelse return;
        const origin_output = origin.output_index orelse return;
        const enclosing = try std.mem.concat(self.allocator, u32, &.{ parents, origin.parent_variants });
        const summary = switch (self.graph.node(origin.call).content) {
            .function_call => |call| self.engine.summaryFor(call.callee),
            .virtual_call => |id| try self.virtualSummary(self.graph.virtual_calls.items[@intFromEnum(id)].safety_methods),
            else => unreachable,
        } orelse return;
        if (origin_output >= summary.outputs.len) return;
        for (summary.outcome_post_states) |outcome| {
            if (outcome.output_index != origin_output) continue;
            try wanted.append(.{ .output_index = output_index, .parent_variants = try std.mem.concat(self.allocator, u32, &.{ enclosing, outcome.parent_variants }), .variant_index = outcome.variant_index });
        }
    }

    fn bindVirtualReceiverValues(self: *Infer, effect: facts.ValueEffect, receiver: u32) anyerror!facts.ValueEffect {
        var result = effect;
        // The erased receiver's provider is not the handle slot. A whole-input
        // forwarding proof cannot substitute the slot's physical observation.
        if (result.reference_relation) |relation| if (relation.source.input_index == receiver) {
            result.reference_relation = null;
        };
        var dependencies = std.array_list.Managed(facts.InputDependency).init(self.allocator);
        var receivers = std.array_list.Managed(facts.InputPath).init(self.allocator);
        for (effect.input_dependencies) |dependency| {
            if (dependency.path.input_index == receiver and dependency.validity_only) {
                try appendInputPath(&receivers, dependency.path);
            } else try appendInputDependency(&dependencies, dependency);
        }
        result.input_dependencies = try dependencies.toOwnedSlice();
        result.input_receiver_values = try receivers.toOwnedSlice();
        if (effect.fields.len != 0) {
            const fields = try self.allocator.dupe(facts.OutputFieldEffect, effect.fields);
            for (fields) |*field| {
                const value = try self.allocator.create(facts.ValueEffect);
                value.* = try self.bindVirtualReceiverValues(field.value.*, receiver);
                field.value = value;
            }
            result.fields = fields;
        }
        if (effect.variants.len != 0) {
            const variants = try self.allocator.dupe(facts.OutputVariantEffect, effect.variants);
            for (variants) |*variant| {
                const value = try self.allocator.create(facts.ValueEffect);
                value.* = try self.bindVirtualReceiverValues(variant.value.*, receiver);
                variant.value = value;
            }
            result.variants = variants;
        }
        return result;
    }

    pub fn contractImplementationSummary(self: *Infer, implementation: graph_mod.GlobalFunctionId, receiver: ?u32) !?facts.SafetySummary {
        return self.implementationSummary(implementation, receiver);
    }

    fn implementationSummary(self: *Infer, implementation: graph_mod.GlobalFunctionId, receiver: ?u32) !?facts.SafetySummary {
        var summary = self.engine.summaryFor(implementation) orelse return null;
        const function = self.graph.function(implementation);
        const outputs = try self.allocator.alloc(facts.ValueEffect, summary.outputs.len);
        for (summary.outputs, 0..) |output, index| outputs[index] = try self.eraseScalarOwnershipTransfers(function, output);
        summary.outputs = outputs;
        summary.input_post_states = try self.normalizeContractPostStates(function, receiver, summary.input_post_states);
        const outcomes = try self.allocator.dupe(facts.OutcomePostStates, summary.outcome_post_states);
        for (outcomes) |*outcome| outcome.input_post_states = try self.normalizeContractPostStates(function, receiver, outcome.input_post_states);
        summary.outcome_post_states = outcomes;
        // Receiver layout disappears at dispatch. Its liveness requirement
        // covers the full receiver contents, which the concrete checker
        // validates before applying this erased summary. This also keeps
        // recursive wrapper composition from growing private field paths.
        var required = std.array_list.Managed(facts.InputPath).init(self.allocator);
        for (summary.required_live_inputs) |path| {
            var erased = path;
            if (receiver != null and path.input_index == receiver.?) erased.projections = &.{};
            try appendInputPath(&required, erased);
        }
        summary.required_live_inputs = try required.toOwnedSlice();
        const guards = try self.allocator.dupe(facts.GuardedSafetyEffects, summary.guarded_effects);
        for (guards) |*guard| {
            const effects = try self.allocator.create(facts.SafetySummary);
            effects.* = guard.effects.*;
            const guarded_outputs = try self.allocator.alloc(facts.ValueEffect, effects.outputs.len);
            for (effects.outputs, guarded_outputs) |output, *target| target.* = try self.eraseScalarOwnershipTransfers(function, output);
            effects.outputs = guarded_outputs;
            effects.input_post_states = try self.normalizeContractPostStates(function, receiver, effects.input_post_states);
            guard.effects = effects;
        }
        summary.guarded_effects = guards;
        return summary;
    }

    fn normalizeContractPostStates(self: *Infer, function: graph_mod.Function, receiver: ?u32, post_states: []const facts.PlacePostState) ![]const facts.PlacePostState {
        var states = std.array_list.Managed(facts.PlacePostState).init(self.allocator);
        for (post_states) |original_state| {
            var state = original_state;
            var ty = self.graph.fields.items[function.input.start + state.target.input_index].ty;
            var copied_field = state.target.storage_domain == null and state.target.projections.len != 0 and self.graph.semanticType(ty) != .pointer;
            var scalar_field = receiver != null and state.target.input_index == receiver.? and state.target.projections.len != 0;
            for (state.target.projections) |projection| {
                if (projection != .field or self.graph.semanticType(ty) == .pointer) copied_field = false;
                if (projection != .dereference and self.graph.semanticType(ty) == .pointer) ty = self.graph.semanticType(ty).pointer.child;
                switch (projection) {
                    .field => |index| {
                        const fields = types.fields(self.graph, ty) orelse {
                            copied_field = false;
                            scalar_field = false;
                            break;
                        };
                        if (index >= fields.len) {
                            copied_field = false;
                            scalar_field = false;
                            break;
                        }
                        ty = (self.graph.fields.items[fields.start + index]).ty;
                    },
                    .dereference => {
                        const current = self.graph.semanticType(ty);
                        if (current != .pointer) {
                            scalar_field = false;
                            break;
                        }
                        ty = current.pointer.child;
                    },
                    .static_index, .dynamic_index => {
                        ty = types.arrayElement(self.graph, ty) orelse {
                            scalar_field = false;
                            break;
                        };
                    },
                    else => {
                        scalar_field = false;
                        break;
                    },
                }
            }
            // A numeric content write cannot introduce hidden dependencies
            // when its value has no capability or lifetime facts. Conservative
            // opaque-access markers are not additional storage permissions.
            const numeric_contents = self.isNumericContents(ty);
            // A write to an embedded numeric field in a by-value argument
            // updates the callee's copy. Crossing a reference would make
            // the destination visible to the caller.
            if (copied_field and numeric_contents and state.initializedness == .initialized and
                !state.ends_previous_roots and !state.refreshes_storage_generation and
                !state.requires_available_destination and state.opaque_ownership == .none and
                state.opaque_storage == null) continue;
            // Numeric place origins retain selector evidence, not hidden
            // lifetime or acquisition permissions. Keep them on the post-value
            // for identity checking, but exclude them from this occupancy test.
            var content_permissions = state.value;
            content_permissions.input_place_values = &.{};
            if (numeric_contents and facts.isEmptyValue(content_permissions))
                state.may_repopulate_opaque_storage = false;
            // Scalar receiver fields are implementation details, not fields of
            // the erased Virtual handle. They carry no published borrow state.
            if (scalar_field and !self.typeContainsPointer(ty) and
                state.initializedness == .initialized and state.opaque_ownership == .none and
                !state.ends_previous_roots and !state.refreshes_storage_generation and
                !state.requires_available_destination and !state.value.explicit_dependency and
                !state.value.fresh_cleanup_obligation and state.value.fresh_owned_roots.len == 0 and state.value.fresh_dependencies.len == 0 and
                state.value.fresh_storage_capabilities.len == 0) continue;
            try states.append(state);
        }
        return states.toOwnedSlice();
    }

    fn eraseScalarOwnershipTransfers(
        self: *Infer,
        function: graph_mod.Function,
        effect: facts.ValueEffect,
    ) !facts.ValueEffect {
        var result = effect;
        const dependencies = try self.allocator.dupe(facts.InputDependency, effect.input_dependencies);
        for (dependencies) |*dependency| {
            if (!dependency.transfers_ownership or dependency.path.projections.len != 0 or
                dependency.path.input_index >= function.input.len) continue;
            const input = self.graph.fields.items[function.input.start + dependency.path.input_index];
            // A syntactic move marks the input path as transferred even when
            // its value cannot carry an owned root. Erase only that vacuous
            // transfer before comparing concrete implementations of a
            // Virtual method; the input's validity dependency remains.
            const cannot_own = switch (self.graph.semanticType(input.ty)) {
                .builtin => |builtin| switch (builtin) {
                    .Int8, .Int16, .Int32, .Int64, .UIntNative, .UInt8, .UInt16, .UInt32, .UInt64, .Float16, .Float32, .Float64, .Bool, .Void, .Type => true,
                    else => false,
                },
                .pointer => true,
                else => false,
            };
            if (cannot_own) dependency.transfers_ownership = false;
        }
        result.input_dependencies = dependencies;
        const fields = try self.allocator.alloc(facts.OutputFieldEffect, effect.fields.len);
        for (effect.fields, 0..) |field, index| {
            const value = try self.allocator.create(facts.ValueEffect);
            value.* = try self.eraseScalarOwnershipTransfers(function, field.value.*);
            fields[index] = .{ .index = field.index, .value = value };
        }
        result.fields = fields;
        const variants = try self.allocator.alloc(facts.OutputVariantEffect, effect.variants.len);
        for (effect.variants, 0..) |variant, index| {
            const value = try self.allocator.create(facts.ValueEffect);
            value.* = try self.eraseScalarOwnershipTransfers(function, variant.value.*);
            variants[index] = .{ .index = variant.index, .value = value };
        }
        result.variants = variants;
        return result;
    }

    // Fixed-point evaluations produce disposable intermediate effects. Only
    // changed summaries survive in the engine; a rejected approximation must
    // not retain another copy of its complete analysis history.
    fn inferPublishedFunction(self: *Infer, function: graph_mod.GlobalFunctionId) !facts.SafetySummary {
        const parent = self.allocator;
        const scratch = self.scratch_allocator orelse parent;
        var arena = std.heap.ArenaAllocator.init(scratch);
        defer arena.deinit();
        self.allocator = arena.allocator();
        defer {
            self.allocator = parent;
            self.bindings.clearRetainingCapacity();
            self.place_bindings.clearRetainingCapacity();
            self.access_place_bindings.clearRetainingCapacity();
            self.local_address_bindings.clearRetainingCapacity();
            self.local_mutation_candidates.clearRetainingCapacity();
            self.local_mutation_projections.clearRetainingCapacity();
            self.addressed_outputs.clearRetainingCapacity();
            self.domain_invalidations.clearRetainingCapacity();
            self.unbound_opaque_dependencies = .{};
        }
        const next = try self.inferFunction(function);
        if (self.engine.summaries.get(function)) |previous|
            if (summaries.summaryEql(previous, next)) return previous;
        var copy: @import("fact_snapshot.zig").Copy = .{ .allocator = self.storage_allocator, .scratch = scratch };
        defer copy.deinit();
        return copy.value(facts.SafetySummary, next);
    }

    fn inferFunction(self: *Infer, function_id: graph_mod.GlobalFunctionId) !facts.SafetySummary {
        const previous_function = self.post_state_function;
        self.post_state_function = function_id;
        defer self.post_state_function = previous_function;
        const function = self.graph.function(function_id);
        const stored = self.engine.summaries.get(function_id) orelse return error.MissingSafetySummary;
        // Only output approximation reuse creates a dependency on ourselves.
        // With no outputs every dimension is computed from the body/callees;
        // recursive calls still record their own dependencies normally.
        const previous = if (stored.outputs.len == 0) stored else self.engine.summaryFor(function_id).?;
        const outputs = try self.allocator.dupe(facts.ValueEffect, previous.outputs);

        // Primitive effects are instantiated at the call site so their fresh
        // identities are call-site stable. Keeping declarations fact-free here
        // also prevents one global primitive root identity leaking across calls.
        if (function.safety_primitive != .none or function.body == null) return .{
            .input_accesses = previous.input_accesses,
            .global_accesses = previous.global_accesses,
            .unknown_access = previous.unknown_access,
            .outputs = outputs,
            .required_live_inputs = previous.required_live_inputs,
            .required_transfers = previous.required_transfers,
            .retired_input_owners = previous.retired_input_owners,
            .unresolved_transfer = previous.unresolved_transfer,
            .required_opaque_inputs = previous.required_opaque_inputs,
            .storage_capability_uses = previous.storage_capability_uses,
            .storage_capability_conflicts = previous.storage_capability_conflicts,
            .storage_observations = previous.required_live_inputs,
            .storage_observation_conflicts = previous.storage_observation_conflicts,
            .input_post_states = previous.input_post_states,
            .outcome_post_states = previous.outcome_post_states,
            .opaque_storage_effects = previous.opaque_storage_effects,
            .opaque_relocation_sources = previous.opaque_relocation_sources,
            .opaque_storage_empties = previous.opaque_storage_empties,
            .completed_executions = previous.completed_executions,
        };

        // Drop activation depends only on the finalized GlobalSG. Cache it
        // across fixed-point reevaluations, independently of inferred effects.
        if (!self.cleanup_activations.contains(function_id)) {
            var activation = try cleanup_activation.collect(self.storage_allocator, self.graph, function_id);
            errdefer activation.deinit();
            try self.cleanup_activations.put(function_id, activation);
        }
        self.cleanup = self.cleanup_activations.getPtr(function_id).?;
        defer self.cleanup = null;

        self.bindings.clearRetainingCapacity();
        self.place_bindings.clearRetainingCapacity();
        self.access_place_bindings.clearRetainingCapacity();
        self.local_address_bindings.clearRetainingCapacity();
        self.local_mutation_candidates.clearRetainingCapacity();
        self.local_mutation_projections.clearRetainingCapacity();
        self.addressed_outputs.clearRetainingCapacity();
        self.domain_invalidations.clearRetainingCapacity();
        self.unbound_opaque_dependencies = .{};
        self.extra_capture_observations.clearRetainingCapacity();
        self.extra_capture_conflicts.clearRetainingCapacity();
        var start = profile.timestamp(self.profile_io);
        try self.inferBlock(function_id, function.body.?, outputs);
        profile.accumulate(self.profile_io, start, &self.output_ns);

        var required_live_inputs = std.array_list.Managed(facts.InputPath).init(self.allocator);
        var accesses = AccessEffects.init(self.allocator);
        defer accesses.inputs.deinit();
        defer accesses.globals.deinit();
        start = profile.timestamp(self.profile_io);
        self.access_sink = &accesses;
        errdefer self.access_sink = null;
        try self.inferRequiredLiveInputsBlock(function_id, function.body.?, &required_live_inputs);
        self.access_sink = null;
        var required_opaque_inputs = std.array_list.Managed(facts.InputPath).init(self.allocator);
        {
            self.collecting_opaque_requirements = true;
            defer self.collecting_opaque_requirements = false;
            try self.inferRequiredLiveInputsBlock(function_id, function.body.?, &required_opaque_inputs);
        }
        profile.accumulate(self.profile_io, start, &self.required_live_ns);

        var post_flow = InputPostStateFlow.init(self.allocator);
        defer post_flow.deinit();
        var observations = std.array_list.Managed(facts.InputPath).init(self.allocator);
        defer observations.deinit();
        var observation_conflicts = std.array_list.Managed(facts.StorageObservationConflict).init(self.allocator);
        defer observation_conflicts.deinit();
        if (self.body_alias_conflicts.get(function_id)) |conflicts| try observation_conflicts.appendSlice(conflicts);
        self.observation_sink = &observations;
        self.observation_conflict_sink = &observation_conflicts;
        defer self.observation_sink = null;
        defer self.observation_conflict_sink = null;
        var post_exits: ?std.array_list.Managed(facts.PlacePostState) = null;
        defer if (post_exits) |*exits| exits.deinit();
        start = profile.timestamp(self.profile_io);
        try self.inferInputPostStates(function_id, function.body.?, &post_flow, &post_exits);
        if (post_flow.reachable) try self.recordOutcomeExit(&post_exits, &post_flow);
        self.observation_sink = null;
        self.observation_conflict_sink = null;

        var post_states = if (post_exits) |*exits|
            try self.cloneInputPostStates(exits)
        else
            std.array_list.Managed(facts.PlacePostState).init(self.allocator);
        defer post_states.deinit();

        profile.accumulate(self.profile_io, start, &self.post_state_ns);
        start = profile.timestamp(self.profile_io);
        var opaque_storage_effects = std.array_list.Managed(facts.OpaqueStorageEffect).init(self.allocator);
        defer opaque_storage_effects.deinit();
        self.opaque_empty_seen = false;
        var relocation_sources = std.array_list.Managed(facts.InputPath).init(self.allocator);
        defer relocation_sources.deinit();
        const opaque_storage_empties = blk: {
            const previous_sink = self.opaque_relocation_sink;
            self.opaque_relocation_sink = &relocation_sources;
            defer self.opaque_relocation_sink = previous_sink;
            break :blk try self.inferOpaqueStorageEffects(
                function_id,
                function.body.?,
                &opaque_storage_effects,
            );
        };
        const has_opaque_empty_effect = self.opaque_empty_seen;
        self.inferring_completions = true;
        self.opaque_empty_seen = false;
        var completion_effects = std.array_list.Managed(facts.OpaqueStorageEffect).init(self.allocator);
        defer completion_effects.deinit();
        const raw_completions = try self.inferOpaqueStorageEffects(function_id, function.body.?, &completion_effects);
        const completed_executions = try self.filterRetainedExecutionCompletions(opaque_storage_effects.items, try self.filterReturnedExecutionCompletions(outputs, raw_completions, null));
        const has_completion_effect = self.opaque_empty_seen;
        self.inferring_completions = false;
        profile.accumulate(self.profile_io, start, &self.opaque_ns);
        start = profile.timestamp(self.profile_io);
        // Each choice is considered independently. We never construct a product
        // of unrelated discriminants; unknown tags retain the common may-effects.
        var outcomes = std.array_list.Managed(facts.OutcomePostStates).init(self.allocator);
        defer outcomes.deinit();
        const common_domains = try self.allocator.dupe(facts.InputDomain, self.domain_invalidations.items);
        const requested_outcomes = if (self.requested_selectors.get(function_id)) |requested| requested.len != 0 else false;
        var forwarded_selectors = std.array_list.Managed(outcome_selectors.Selector).init(self.allocator);
        defer forwarded_selectors.deinit();
        try self.forwardingSelectors(function_id, function.body.?, &forwarded_selectors);
        if (post_states.items.len != 0 or common_domains.len != 0 or requested_outcomes or has_opaque_empty_effect or has_completion_effect or forwarded_selectors.items.len != 0) {
            for (0..function.output.len) |output_index| {
                const output_ty = self.graph.fields.items[function.output.start + @as(u32, @intCast(output_index))].ty;
                var wanted = std.array_list.Managed(outcome_selectors.Selector).init(self.allocator);
                defer wanted.deinit();
                try wanted.appendSlice(self.requested_selectors.get(function_id) orelse &.{});
                for (previous.outcome_post_states) |outcome| try wanted.append(.{ .output_index = outcome.output_index, .parent_variants = outcome.parent_variants, .variant_index = outcome.variant_index });
                try wanted.appendSlice(forwarded_selectors.items);
                for (try outcome_selectors.partition(self.allocator, self.graph, @intCast(output_index), output_ty, wanted.items)) |selector| {
                    self.selected_outcome = .{ .output_index = @intCast(output_index), .parent_variants = selector.parent_variants, .variant_index = selector.variant_index, .binding = self.graph.binding_refs.items[function.output_bindings.start + @as(u32, @intCast(output_index))] };
                    defer self.selected_outcome = null;
                    self.selected_forward = null;
                    self.selected_forward_applied = false;
                    defer self.selected_forward = null;
                    try self.selectForwardedCall(function_id, function.body.?);
                    self.domain_invalidations.clearRetainingCapacity();
                    var outcome_flow = InputPostStateFlow.init(self.allocator);
                    defer outcome_flow.deinit();
                    if (self.graph.binding(self.selected_outcome.?.binding).initialization) |initialization| {
                        const known = try self.knownOutcome(try self.inferExpression(function_id, initialization), selector.parent_variants);
                        outcome_flow.outcome = self.classifyOutcome(known.variant, known.mismatch);
                    }
                    var outcome_exits: ?std.array_list.Managed(facts.PlacePostState) = null;
                    defer if (outcome_exits) |*exits| exits.deinit();
                    try self.inferInputPostStates(function_id, function.body.?, &outcome_flow, &outcome_exits);
                    if (outcome_flow.reachable) try self.recordOutcomeExit(&outcome_exits, &outcome_flow);
                    // The same selected call is interpreted at its original position.
                    // Empty-state guarantees intersect returning exits independently
                    // of generation may-effects and never recover caller snapshots.
                    const selected_domains = try self.allocator.dupe(facts.InputDomain, self.domain_invalidations.items);
                    self.selected_forward_applied = false;
                    var selected_opaque_effects = std.array_list.Managed(facts.OpaqueStorageEffect).init(self.allocator);
                    defer selected_opaque_effects.deinit();
                    const selected_empties = if (has_opaque_empty_effect)
                        try self.inferOpaqueStorageEffects(function_id, function.body.?, &selected_opaque_effects)
                    else
                        opaque_storage_empties;
                    self.selected_forward_applied = false;
                    self.inferring_completions = true;
                    const raw_selected_completions = if (has_completion_effect)
                        try self.inferOpaqueStorageEffects(function_id, function.body.?, &completion_effects)
                    else
                        completed_executions;
                    self.inferring_completions = false;
                    const retained = if (has_opaque_empty_effect) selected_opaque_effects.items else opaque_storage_effects.items;
                    const selected_completions = try self.filterRetainedExecutionCompletions(retained, try self.filterReturnedExecutionCompletions(outputs, raw_selected_completions, selector));
                    try outcomes.append(.{
                        .reachable = outcome_exits != null,
                        .output_index = @intCast(output_index),
                        .parent_variants = selector.parent_variants,
                        .variant_index = selector.variant_index,
                        .input_post_states = if (outcome_exits) |exits| try self.allocator.dupe(facts.PlacePostState, exits.items) else &.{},
                        .invalidated_domains = selected_domains,
                        .opaque_storage_empties = selected_empties,
                        .completed_executions = selected_completions,
                    });
                }
            }
        }
        self.domain_invalidations.clearRetainingCapacity();
        try self.domain_invalidations.appendSlice(common_domains);
        const outcome_post_states = try outcomes.toOwnedSlice();

        profile.accumulate(self.profile_io, start, &self.outcome_ns);
        start = profile.timestamp(self.profile_io);
        // Local hidden domains have no input path. Until exact returned-domain
        // identity is represented, retain their possible input provenance on
        // owning or reference-containing outputs. Cleanup obligations alone
        // cannot identify hidden borrows: plain records can carry them too.
        // This is a conservative union, never fresh ownership.
        // Effects are indexed by lexical output bindings, so their types are
        // the corresponding source of output shape information.
        const output_binding_ids = self.graph.binding_refs.items[function.output_bindings.start..][0..function.output_bindings.len];
        const has_hidden_dependencies = !facts.isEmptyValue(self.unbound_opaque_dependencies);
        for (outputs, output_binding_ids) |*output, binding| if (has_hidden_dependencies and
            (effectOwnsValue(output.*) or self.typeContainsPointer(self.graph.binding(binding).ty)))
        {
            output.* = try self.mergeValueEffects(output.*, self.unbound_opaque_dependencies);
        };

        if (function.flags.is_deinit) {
            const input_fields = self.graph.fields.items[function.input.start..][0..function.input.len];
            for (input_fields, 0..) |input_field, index| {
                if (!std.mem.eql(u8, self.graph.text(input_field.name), "self")) continue;
                const mutable_pointer = switch (self.graph.semanticType(input_field.ty)) {
                    .pointer => |pointer| pointer.mutability == .read_write,
                    else => false,
                };
                if (!mutable_pointer) continue;
                const target = facts.InputPath{ .input_index = @intCast(index) };
                // The final whole-receiver destruction supersedes post-values
                // of its owned fields. Keep effects through borrowed references:
                // those address other storage, which this destructor cannot end.
                var post_index: usize = 0;
                while (post_index < post_states.items.len) {
                    const path = post_states.items[post_index].target;
                    const owned_field = path.input_index == index and path.storage_domain == null and
                        path.projections.len != 0 and for (path.projections) |projection|
                    {
                        if (projection == .dereference) break false;
                    } else true;
                    if (owned_field) {
                        _ = post_states.orderedRemove(post_index);
                    } else post_index += 1;
                }
                try self.recordInputPostState(
                    &post_states,
                    &.{target},
                    .{ .deinitialized = true },
                    .{},
                    true,
                    false,
                    false,
                    false,
                    .preserved,
                );
                break;
            }
        }

        // Consuming a referent or ending its generation requires write
        // authority even when cleanup has no explicit pointer store.
        for (post_states.items) |post| {
            if (post.target.input_index >= function.input.len) continue;
            const ty = self.graph.fields.items[function.input.start + post.target.input_index].ty;
            if (!self.pathReachesReferent(ty, post.target.projections)) continue;
            if (post.ends_previous_roots or post.refreshes_storage_generation or
                post.initializedness == .moved or post.initializedness == .deinitialized or
                post.initialization == .definite)
                try accesses.addInput(post.target, .write);
        }
        for (common_domains) |domain| {
            var target = domain.path;
            target.storage_domain = domain.domain_index;
            try accesses.addInput(target, .write);
        }

        // This finite domain tracks authorization separately from lifetime:
        // counts saturate at two, so recursion can express repeated consumption
        // without growing symbolic histories or introducing another scheduler.
        start = profile.timestamp(self.profile_io);
        var capability_flow = CapabilityFlow.init(self.allocator);
        defer capability_flow.deinit();
        var capability_exits: ?CapabilityFlow = null;
        defer if (capability_exits) |*exit| exit.deinit();
        try self.infer_capability_block(function_id, function.body.?, &capability_flow, &capability_exits);
        // With no earlier exit, the fallthrough already is the final flow.
        if (capability_flow.reachable and capability_exits != null) try self.join_capability_alternative(&capability_flow, &capability_exits);
        profile.accumulate(self.profile_io, start, &self.capability_flow_ns);
        const counts = if (capability_exits) |exit| exit.counts.items else capability_flow.counts.items;
        var capability_uses = std.array_list.Managed(facts.StorageCapabilityUse).init(self.allocator);
        for (counts) |count| if (count.source == .input) {
            try capability_uses.append(.{ .target = count.source.input, .minimum = count.minimum, .maximum = count.maximum, .requires_authorization = count.requires_authorization });
        };
        var capability_conflicts = std.array_list.Managed(facts.StorageCapabilityConflict).init(self.allocator);
        const conflicts = if (capability_exits) |exit| exit.conflicts.items else capability_flow.conflicts.items;
        for (conflicts) |pair| if (pair.first == .input and pair.second == .input) {
            try capability_conflicts.append(.{ .first = pair.first.input, .second = pair.second.input });
        };
        const returned_bindings = if (capability_exits) |exit| exit.bindings else capability_flow.bindings;
        const output_bindings = self.graph.binding_refs.items[function.output_bindings.start..][0..function.output_bindings.len];
        const output_fields = self.graph.fields.items[function.output.start..][0..function.output.len];
        if (accesses.reference_writes) {
            for (accesses.inputs.items) |access| for (access.target.projections) |projection| {
                if (projection == .dereference) accesses.unknown = true;
            };
        }
        var stable_reference_sources = !accesses.unknown and !accesses.reference_writes;
        for (accesses.inputs.items) |access| if (access.mode == .write) {
            stable_reference_sources = false;
        };
        for (accesses.globals.items) |access| if (access.mode == .write) {
            stable_reference_sources = false;
        };
        for (outputs, output_bindings, 0..) |*output, binding, index| {
            if (index >= output_fields.len) continue;
            if (returned_bindings.get(binding)) |origin| {
                output.* = try self.overlay_capability_outputs(output.*, origin.*, output_fields[index].ty);
                if (stable_reference_sources) output.* = try self.overlayReturnedReferenceRelations(function_id, output.*, origin.*, output_fields[index].ty);
            }
        }
        for (outputs) |*output| output.* = try self.mark_unavailable_fresh_storage(output.*, counts);
        for (post_states.items) |*post| post.value = try self.mark_unavailable_fresh_storage(post.value, counts);
        for (outcome_post_states) |outcome| for (@constCast(outcome.input_post_states)) |*post| {
            post.value = try self.mark_unavailable_fresh_storage(post.value, counts);
        };

        // Publish identity only after proving the complete forwarding body.
        // May-dependencies cannot establish this universal return guarantee.
        const forwarding = @import("lexical_forwarding.zig");
        // Try strongest to weakest. Compute links only for grades a pointer output needs.
        const grades = std.enums.values(facts.ReferenceRelation.Grade);
        var call_sets = [_]?[]const forwarding.ForwardedCall{null} ** grades.len;
        var exact_moved_input: ?u32 = null;
        var owning_calls: ?[]const forwarding.ForwardedCall = null;
        var preserving_statements: ?[]const graph_mod.GlobalNodeId = null;
        for (outputs, 0..) |*output, output_index| {
            if (outputs.len == 1 and !output.fields_are_updates and
                preservesOwnerAccess(accesses.unknown, accesses.inputs.items, accesses.globals.items) and
                accesses.deferred_virtual.items.len == 0 and post_states.items.len == 0) for (output.input_dependencies) |dependency|
            {
                const path = dependency.path;
                if (!dependency.transfers_ownership or dependency.validity_only or path.projections.len != 0 or
                    path.storage_domain != null or path.input_index >= function.input.len or output_index >= output_fields.len) continue;
                const input_type = self.graph.fields.items[function.input.start + path.input_index].ty;
                if (!types.equal(self.graph, input_type, output_fields[output_index].ty)) continue;
                if (try self.effectProvesExactMove(function_id, path.input_index)) {
                    exact_moved_input = path.input_index;
                    break;
                }
                if (owning_calls == null) owning_calls = try self.forwardedCalls(function, .owning);
                const source: primitives.MethodSafetyContract.Dependency = .{
                    .input_index = path.input_index,
                    .output_index = @intCast(output_index),
                };
                const exact = try forwarding.provesWithCalls(self.allocator, self.graph, function, source, true, owning_calls.?);
                if (!exact and preserving_statements == null) preserving_statements = try self.owningPreservingStatements(function_id);
                if (exact or try forwarding.provesWithDataEffects(self.allocator, self.graph, function, source, true, owning_calls.?, preserving_statements.?)) {
                    exact_moved_input = path.input_index;
                    break;
                }
            };
            const embedded_relation = output.reference_relation;
            output.reference_relation = null;
            if (stable_reference_sources) if (embedded_relation) |relation| {
                if (relation.source.projections.len != 0 and self.embeddedInputReference(function_id, relation.source))
                    output.reference_relation = relation;
            };
            if (output_index >= output_fields.len) continue;
            const output_type = output_fields[output_index].ty;
            const input_bindings = self.graph.binding_refs.items[function.input_bindings.start..][0..function.input_bindings.len];
            if (stable_reference_sources and post_states.items.len == 0 and output_index < function.output_bindings.len and
                @import("value_shape.zig").containsObservation(self.graph, output_type))
            {
                if (try self.effectPublication(function_id)) |publication| {
                    var path: std.ArrayList(facts.Projection) = .empty;
                    defer path.deinit(self.allocator);
                    const binding = output_bindings[output_index];
                    const projected = try self.overlayGraphReferenceRelations(function_id, publication, binding, input_bindings, output.*, output_type, &path);
                    output.* = projected;
                    if (output.reference_relation != null) continue;
                }
            }
            if (self.graph.semanticType(output_type) != .pointer) continue;
            for (input_bindings, 0..) |binding, input_index| {
                if (self.graph.semanticType(self.graph.binding(binding).ty) != .pointer) continue;
                const relation = primitives.MethodSafetyContract.Dependency{
                    .input_index = @intCast(input_index),
                    .output_index = @intCast(output_index),
                };
                for (grades, &call_sets) |grade, *calls| {
                    if (grade == .identity and !types.equal(self.graph, self.graph.binding(binding).ty, output_fields[output_index].ty)) continue;
                    if (calls.* == null) calls.* = try self.forwardedCalls(function, .{ .reference = grade });
                    if (try forwarding.provesWithCalls(self.allocator, self.graph, function, relation, false, calls.*.?)) {
                        output.reference_relation = .{ .source = .{ .input_index = @intCast(input_index) }, .grade = grade };
                        break;
                    }
                } else continue;
                break;
            }
        }
        profile.accumulate(self.profile_io, start, &self.capability_ns);
        try accesses.closeVirtualAccess();
        if (accesses.unknown or accesses.reference_writes or accesses.unstable_targets) {
            for (accesses.transfers.items) |target| for (target.projections) |projection| {
                if (projection == .dereference) accesses.unresolved_transfer = true;
            };
        }
        var summary: facts.SafetySummary = .{
            .input_accesses = try accesses.inputs.toOwnedSlice(),
            .global_accesses = try accesses.globals.toOwnedSlice(),
            .unknown_access = accesses.unknown or (accesses.has_loops and accesses.unstable_targets),
            .exact_moved_input = exact_moved_input,
            .outputs = outputs,
            .storage_capability_uses = try capability_uses.toOwnedSlice(),
            .storage_capability_conflicts = try capability_conflicts.toOwnedSlice(),
            .storage_observations = try observations.toOwnedSlice(),
            .storage_observation_conflicts = try observation_conflicts.toOwnedSlice(),
            .required_live_inputs = try required_live_inputs.toOwnedSlice(),
            .required_transfers = try accesses.transfers.toOwnedSlice(),
            .retired_input_owners = try accesses.retired_owners.toOwnedSlice(),
            .unresolved_transfer = accesses.unresolved_transfer,
            .required_opaque_inputs = try required_opaque_inputs.toOwnedSlice(),
            .input_post_states = try post_states.toOwnedSlice(),
            .outcome_post_states = outcome_post_states,
            .opaque_storage_effects = try opaque_storage_effects.toOwnedSlice(),
            .opaque_relocation_sources = try relocation_sources.toOwnedSlice(),
            .opaque_storage_empties = opaque_storage_empties,
            .completed_executions = completed_executions,
            .invalidated_domains = try self.domain_invalidations.toOwnedSlice(),
        };
        start = profile.timestamp(self.profile_io);
        defer profile.accumulate(self.profile_io, start, &self.guards_ns);
        summary.guarded_effects = try self.inferEntryChoiceOutputGuards(function_id, summary, &summary.guarded_returns_complete);
        if (summary.guarded_effects.len == 0) summary.guarded_effects = try self.inferForwardedGeneralGuards(function_id, summary, &summary.guarded_returns_complete);
        try self.mergeCaptureObligations(&summary);
        if (self.body_output_alternatives.get(function_id)) |alternatives| summary = try self.withBodyOutputAlternatives(summary, alternatives);
        if (self.body_alias_conflicts.get(function_id)) |body_conflicts| summary = try self.withAliasConflicts(summary, body_conflicts, self.allocator);
        return summary;
    }

    /// Audited views retain backing under their existing physical preconditions.
    /// An offset must remain in the same allocation and generation; this
    /// relation proves neither containment in the source view nor exact identity.
    fn primitiveReferenceRelation(self: *Infer, function: graph_mod.Function) ?facts.ReferenceRelation {
        if (function.input.len == 0 or function.output.len != 1) return null;
        if (self.graph.semanticType(self.graph.fields.items[function.input.start].ty) != .pointer or
            self.graph.semanticType(self.graph.fields.items[function.output.start].ty) != .pointer) return null;
        const grade: @FieldType(facts.ReferenceRelation, "grade") = if (primitive_transfer.forwardsIdenticalReference(self.graph, function))
            .identity
        else if (primitive_transfer.preservesReferenceStorage(self.graph, function))
            .contained
        else switch (function.safety_primitive) {
            .reinterpret_reference, .mutable_reinterpret_reference, .reference_offset, .mutable_reference_offset => .backing,
            .depend_on, .restrict_reference => if (types.equal(self.graph, self.graph.fields.items[function.input.start].ty, self.graph.fields.items[function.output.start].ty)) @as(@FieldType(facts.ReferenceRelation, "grade"), .identity) else return null,
            else => return null,
        };
        if (grade == .backing) {
            const child = self.graph.semanticType(self.graph.fields.items[function.input.start].ty).pointer.child;
            const source = self.graph.semanticType(child);
            // Any's ABI byte is not evidence of an observed physical extent.
            // Empty referents can share an address without sharing backing.
            if (source == .builtin and source.builtin == .Any) return null;
            if ((types.sizeOf(self.graph, child) catch return null) == 0) return null;
        }
        return .{ .source = .{ .input_index = 0 }, .grade = grade };
    }

    /// Ordinary array indexing checks bounds before address formation. Keep
    /// the index effect-free for this lexical proof; raw pointer offsets and
    /// reference-valued element loads are deliberately not derivation sources.
    fn checkedArrayElementSource(self: *Infer, function: graph_mod.Function, node: graph_mod.GlobalNodeId) ?graph_mod.GlobalNodeId {
        const expression = self.graph.node(node).content;
        if (expression != .address_of) return null;
        const selected = self.graph.node(expression.address_of).content;
        if (selected != .array_index) return null;
        const access = selected.array_index;
        if (types.arrayElement(self.graph, access.array_type) == null) return null;
        switch (self.graph.node(access.index).content) {
            .int_literal => {},
            .binding_use => |binding| {
                const inputs = self.graph.binding_refs.items[function.input_bindings.start..][0..function.input_bindings.len];
                if (std.mem.indexOfScalar(graph_mod.GlobalBindingId, inputs, binding) == null) return null;
                const ty = self.graph.semanticType(self.graph.binding(binding).ty);
                if (ty != .builtin or ty.builtin != .UIntNative) return null;
            },
            else => return null,
        }
        const base = self.graph.node(access.array_ptr).content;
        // The array-index node can name the dereferenced array value. Its
        // backing observation belongs to the pointer used for that load.
        return if (base == .dereference) base.dereference.pointer else access.array_ptr;
    }

    fn isNumericContents(self: *const Infer, ty: graph_mod.GlobalTypeId) bool {
        return switch (self.graph.semanticType(ty)) {
            .builtin => |builtin| switch (builtin) {
                .Int8, .Int16, .Int32, .Int64, .UIntNative, .UInt8, .UInt16, .UInt32, .UInt64, .Float16, .Float32, .Float64, .Bool => true,
                else => false,
            },
            else => false,
        };
    }

    fn overlayGraphReferenceRelations(
        self: *Infer,
        function: graph_mod.GlobalFunctionId,
        publication: *const @import("relocation_effects.zig").ReducedRelocations.FlowPublication,
        result: graph_mod.GlobalBindingId,
        inputs: []const graph_mod.GlobalBindingId,
        value: facts.ValueEffect,
        ty: graph_mod.GlobalTypeId,
        path: *std.ArrayList(facts.Projection),
    ) anyerror!facts.ValueEffect {
        const shape = @import("value_shape.zig");
        var updated = value;
        switch (shape.describe(self.graph, ty)) {
            .reference => {
                const origin = publication.exactReferenceSourceAt(result, path.items) orelse return value;
                const index = std.mem.indexOfScalar(graph_mod.GlobalBindingId, inputs, origin.binding) orelse return value;
                const source: facts.InputPath = .{ .input_index = @intCast(index), .projections = origin.projections };
                if (source.projections.len != 0 and !self.embeddedInputReference(function, source)) return value;
                var source_type = self.graph.binding(origin.binding).ty;
                for (source.projections) |projection|
                    source_type = shape.projectedType(self.graph, source_type, projection) orelse return value;
                if (!types.equal(self.graph, source_type, ty)) return value;
                updated.reference_relation = .{
                    .source = .{ .input_index = source.input_index, .projections = try self.allocator.dupe(facts.Projection, source.projections) },
                    .grade = .identity,
                };
            },
            .record => {
                if (value.fields.len == 0) return value;
                const fields = try self.allocator.dupe(facts.OutputFieldEffect, value.fields);
                for (fields) |*field| {
                    const projection: facts.Projection = .{ .field = field.index };
                    const child_type = shape.projectedType(self.graph, ty, projection) orelse continue;
                    if (!shape.containsObservation(self.graph, child_type)) continue;
                    try path.append(self.allocator, projection);
                    defer _ = path.pop();
                    const child = try self.allocator.create(facts.ValueEffect);
                    child.* = try self.overlayGraphReferenceRelations(function, publication, result, inputs, field.value.*, child_type, path);
                    field.value = child;
                }
                updated.fields = fields;
            },
            else => {},
        }
        return updated;
    }

    fn effectProvesExactMove(self: *Infer, function_id: graph_mod.GlobalFunctionId, input_index: u32) !bool {
        const function = self.graph.function(function_id);
        if (input_index >= function.input_bindings.len) return false;
        const binding = self.graph.binding_refs.items[function.input_bindings.start + input_index];
        const publication = (try self.effectPublication(function_id)) orelse return false;
        return publication.provesExactMovedInput(binding);
    }

    fn effectPublication(self: *Infer, function_id: graph_mod.GlobalFunctionId) !?*const @import("relocation_effects.zig").ReducedRelocations.FlowPublication {
        if (self.effect_publisher == null)
            self.effect_publisher = @import("relocation_effects.zig").ReducedRelocations.Publisher.init(self.storage_allocator, self.graph);
        const publisher = &self.effect_publisher.?;
        return publisher.inferFlow(function_id) catch |err| switch (err) {
            error.OutOfMemory => return err,
            // A graph proof is optional for bodies outside its current domain.
            else => return null,
        };
    }

    fn preservesOwnerAccess(unknown: bool, inputs: []const facts.InputAccess, globals: []const facts.GlobalAccess) bool {
        if (unknown) return false;
        for (inputs) |access| {
            if (access.virtual_method != null or (access.mode == .write and !access.numeric_backing_write)) return false;
        }
        for (globals) |access| if (access.mode == .write) return false;
        return true;
    }

    fn checkedNumericBacking(self: *Infer, pointer: graph_mod.GlobalNodeId, relation: facts.ReferenceRelation) bool {
        if (relation.grade != .checked_backing) return false;
        const ty = self.graph.semanticType(self.graph.node(pointer).ty orelse return false);
        return ty == .pointer and self.isNumericContents(ty.pointer.child) and !types.hasDestructor(self.graph, ty.pointer.child);
    }

    fn owningPreservingStatements(self: *Infer, function: graph_mod.GlobalFunctionId) ![]const graph_mod.GlobalNodeId {
        const body = self.graph.blocks.items[@intFromEnum(self.graph.function(function).body.?)];
        var nodes: std.ArrayList(graph_mod.GlobalNodeId) = .empty;
        for (self.graph.node_refs.items[body.nodes.start..][0..body.nodes.len]) |id| {
            const preserves = switch (self.graph.node(id).content) {
                .binding_declaration => |binding| if (self.graph.binding(binding).initialization) |value|
                    self.ownerPreservingExpression(value, 0)
                else
                    false,
                .pointer_assignment => |assignment| blk: {
                    if (!self.ownerPreservingExpression(assignment.pointer, 0) or !self.ownerPreservingExpression(assignment.value, 0)) break :blk false;
                    const pointer = try self.inferExpression(function, assignment.pointer);
                    const relation = pointer.reference_relation orelse break :blk false;
                    break :blk self.checkedNumericBacking(assignment.pointer, relation) and self.embeddedInputReference(function, relation.source);
                },
                else => self.ownerPreservingExpression(id, 0),
            };
            if (preserves) try nodes.append(self.allocator, id);
        }
        return nodes.toOwnedSlice(self.allocator);
    }

    fn ownerPreservingExpression(self: *Infer, id: graph_mod.GlobalNodeId, depth: usize) bool {
        if (depth >= 64) return false;
        return switch (self.graph.node(id).content) {
            .binding_use, .bool_literal, .int_literal, .float_literal => true,
            .address_of, .denied_implicit_copy => |value| self.ownerPreservingExpression(value, depth + 1),
            .struct_field_access => |field| self.ownerPreservingExpression(field.value, depth + 1),
            .dereference => |read| self.ownerPreservingExpression(read.pointer, depth + 1),
            .choice_literal => |choice| if (choice.payload) |payload| self.ownerPreservingExpression(payload, depth + 1) else true,
            .struct_value_literal => |record| blk: {
                for (self.graph.value_fields.items[record.fields.start..][0..record.fields.len]) |field| {
                    if (!self.ownerPreservingExpression(field.value, depth + 1)) break :blk false;
                }
                break :blk true;
            },
            .function_call => |call| blk: {
                if (call.callee_value != null) break :blk false;
                const summary = self.engine.summaryFor(call.callee) orelse break :blk false;
                if (!preservesOwnerAccess(summary.unknown_access, summary.input_accesses, summary.global_accesses) or summary.input_post_states.len != 0 or summary.outcome_post_states.len != 0 or
                    summary.invalidated_domains.len != 0 or summary.opaque_storage_effects.len != 0 or
                    summary.retired_input_owners.len != 0 or summary.storage_capability_uses.len != 0 or
                    summary.guarded_effects.len != 0 or summary.opaque_storage_empties.len != 0 or
                    summary.completed_executions.len != 0 or summary.unresolved_transfer) break :blk false;
                break :blk self.ownerPreservingExpression(call.input, depth + 1);
            },
            else => false,
        };
    }

    const ForwardingMode = union(enum) {
        reference: @FieldType(facts.ReferenceRelation, "grade"),
        owning,
    };

    fn forwardedCalls(self: *Infer, function: graph_mod.Function, mode: ForwardingMode) ![]const @import("lexical_forwarding.zig").ForwardedCall {
        const block = self.graph.blocks.items[@intFromEnum(function.body orelse return &.{})];
        var calls: std.ArrayList(@import("lexical_forwarding.zig").ForwardedCall) = .empty;
        var nodes: std.ArrayList(graph_mod.GlobalNodeId) = .empty;
        defer nodes.deinit(self.allocator);
        try nodes.appendSlice(self.allocator, self.graph.node_refs.items[block.nodes.start..][0..block.nodes.len]);
        while (nodes.pop()) |node| {
            if (mode == .owning and self.graph.node(node).content == .if_statement) {
                const branch = self.graph.node(node).content.if_statement;
                const alternative = branch.else_block orelse continue;
                for ([_]graph_mod.GlobalBlockId{ branch.then_block, alternative }) |id| {
                    const arm = self.graph.blocks.items[@intFromEnum(id)];
                    if (arm.nodes.len != 1) continue;
                    const child = self.graph.node_refs.items[arm.nodes.start];
                    if (self.graph.node(child).content == .assignment)
                        try nodes.append(self.allocator, child);
                }
                continue;
            }
            var value = switch (self.graph.node(node).content) {
                .assignment => |assignment| assignment.value,
                .binding_declaration => |binding| self.graph.binding(binding).initialization orelse continue,
                else => continue,
            };
            links: for (0..self.graph.nodes.items.len) |_| {
                if (mode == .reference and mode.reference != .identity) if (self.checkedArrayElementSource(function, value)) |base| {
                    try calls.append(self.allocator, .{ .call = value, .argument = base });
                    value = base;
                    continue;
                };
                const selected = switch (self.graph.node(value).content) {
                    .function_call => |call| blk: {
                        if (call.callee_value != null) break;
                        if (self.structArguments(call.input)) |arguments| {
                            if (mode == .reference and self.isZeroReferenceOffset(self.graph.function(call.callee), arguments)) {
                                try calls.append(self.allocator, .{ .call = value, .argument = arguments[0].value });
                                value = arguments[0].value;
                                continue;
                            }
                        }
                        break :blk .{ self.engine.summaryFor(call.callee) orelse break, call.input };
                    },
                    .virtual_call => |id| blk: {
                        if (mode == .owning) break;
                        const call = self.graph.virtual_calls.items[@intFromEnum(id)];
                        break :blk .{ try self.virtualSummary(call.safety_methods) orelse break, call.input };
                    },
                    else => break,
                };
                if (selected[0].outputs.len != 1) break;
                const arguments = self.structArguments(selected[1]) orelse break;
                const input_index = switch (mode) {
                    .owning => blk: {
                        const moved = selected[0].exact_moved_input orelse break;
                        // The summary certifies the call's output. Any other
                        // argument evaluation must independently preserve the
                        // submitted owner before the call takes custody.
                        for (arguments, 0..) |extra, index|
                            if (index != moved and !self.ownerPreservingExpression(extra.value, 0)) break :links;
                        break :blk moved;
                    },
                    .reference => |grade| blk: {
                        const relation = selected[0].outputs[0].reference_relation orelse break;
                        if (!facts.ReferenceRelation.implies(relation.grade, grade)) break;
                        const source = relation.source;
                        if (source.storage_domain != null or source.projections.len != 0) break;
                        break :blk source.input_index;
                    },
                };
                if (input_index >= arguments.len) break;
                const argument = arguments[input_index].value;
                var seen = false;
                for (calls.items) |call| if (call.call == value) {
                    seen = true;
                    break;
                };
                if (seen) break;
                try calls.append(self.allocator, .{ .call = value, .argument = argument });
                value = argument;
            }
        }
        return calls.toOwnedSlice(self.allocator);
    }

    fn isZeroReferenceOffset(self: *Infer, function: graph_mod.Function, arguments: []const graph_mod.ValueField) bool {
        return switch (function.safety_primitive) {
            .reference_offset, .mutable_reference_offset => arguments.len == 2 and self.staticIndex(arguments[1].value) == 0,
            else => false,
        };
    }

    /// Forward exact outputs of one call through a straight-line wrapper.
    /// Reject additional effects: entry selectors describe the original call,
    /// and cannot be reconstructed from a mutable argument at a later use.
    fn inferForwardedGeneralGuards(self: *Infer, function_id: graph_mod.GlobalFunctionId, summary: facts.SafetySummary, complete: *bool) ![]const facts.GuardedSafetyEffects {
        const function = self.graph.function(function_id);
        if (function.body == null or summary.outputs.len == 0) return &.{};
        const block = self.graph.blocks.items[@intFromEnum(function.body.?)];
        const origins = try self.allocator.alloc(?ForwardOrigin, summary.outputs.len);
        @memset(origins, null);
        var source_call: ?graph_mod.GlobalNodeId = null;
        for (self.graph.node_refs.items[block.nodes.start..][0..block.nodes.len]) |node| switch (self.graph.node(node).content) {
            .binding_declaration => |binding| {
                const declaration = self.graph.binding(binding);
                if (declaration.deferred_initialization or declaration.initialization == null) continue;
                const initializer = declaration.initialization.?;
                const origin = try self.expressionForwardOrigin(initializer) orelse {
                    if (!self.entryOutputExpressionSafe(initializer)) return &.{};
                    continue;
                };
                if (source_call != null and source_call.? != origin.call) return &.{};
                source_call = origin.call;
            },
            .assignment => |assignment| {
                const index = self.outputIndex(function_id, assignment.binding) orelse return &.{};
                if (origins[index] != null) return &.{};
                const origin = try self.expressionForwardOrigin(assignment.value) orelse return &.{};
                if (origin.output_index == null or origin.parent_variants.len != 0) return &.{};
                if (source_call != null and source_call.? != origin.call) return &.{};
                source_call = origin.call;
                origins[index] = origin;
            },
            .auto_deinit_binding => |id| {
                const cleanup = self.graph.auto_deinits.items[@intFromEnum(id)];
                if (cleanup.deinit_fn != null or cleanup.fields.len != 0) return &.{};
            },
            .return_statement => |ret| if (ret.expression != null or ret.cleanup.len != 0) return &.{},
            else => return &.{},
        };
        for (origins) |origin| if (origin == null) return &.{};
        const call_node = source_call orelse return &.{};
        const called = switch (self.graph.node(call_node).content) {
            .function_call => |call| .{ self.engine.summaryFor(call.callee) orelse return &.{}, call.input },
            .virtual_call => |id| blk: {
                const call = self.graph.virtual_calls.items[@intFromEnum(id)];
                break :blk .{ try self.virtualSummary(call.safety_methods) orelse return &.{}, call.input };
            },
            else => return &.{},
        };
        const arguments = self.structArguments(called[1]) orelse return &.{};
        for (arguments) |argument| if (!self.entryOutputExpressionSafe(argument.value)) return &.{};
        var guards: std.ArrayList(facts.GuardedSafetyEffects) = .empty;
        for (called[0].guarded_effects) |guarded| {
            if (guarded.conditions.impossible) continue;
            var terms: std.ArrayList(facts.ChoiceCondition) = .empty;
            var supported = true;
            for (guarded.conditions.terms) |condition| {
                if (condition.subject == .output) {
                    var mapped = false;
                    for (origins, 0..) |origin, index| if (origin.?.output_index.? == condition.index) {
                        var term = condition;
                        term.index = @intCast(index);
                        try terms.append(self.allocator, term);
                        mapped = true;
                    };
                    if (!mapped) {
                        supported = false;
                        break;
                    }
                } else {
                    if (condition.index >= arguments.len) {
                        supported = false;
                        break;
                    }
                    const argument = arguments[condition.index].value;
                    const paths = try self.inferInputPaths(function_id, argument);
                    if (paths.len != 1 or paths[0].storage_domain != null) {
                        supported = false;
                        break;
                    }
                    var term = condition;
                    term.index = paths[0].input_index;
                    term.projections = try std.mem.concat(self.allocator, facts.Projection, &.{ paths[0].projections, condition.projections });
                    try terms.append(self.allocator, term);
                }
            }
            if (!supported) return &.{};
            const outputs = try self.allocator.alloc(facts.ValueEffect, origins.len);
            for (origins, outputs) |origin, *output| {
                const effect = guarded.effects.outputs[origin.?.output_index.?];
                output.* = try self.rebaseFreshSources(try self.substituteOutput(function_id, effect, arguments), call_node);
            }
            const effects = try self.allocator.create(facts.SafetySummary);
            effects.* = summary;
            effects.outputs = outputs;
            effects.guarded_effects = &.{};
            try guards.append(self.allocator, .{ .conditions = try @import("choice_conditions.zig").normalize(self.allocator, terms.items), .effects = effects });
        }
        complete.* = called[0].guarded_returns_complete;
        return try guards.toOwnedSlice(self.allocator);
    }

    const EntryOutputFlow = struct {
        conditions: facts.ChoiceConditions = .{},
        outputs: []facts.ValueEffect,
        initialized: []bool,
        reachable: bool = true,

        fn clone(self: EntryOutputFlow, allocator: std.mem.Allocator) !EntryOutputFlow {
            var result = self;
            result.outputs = try allocator.dupe(facts.ValueEffect, self.outputs);
            result.initialized = try allocator.dupe(bool, self.initialized);
            return result;
        }
    };

    /// Stable selection bodies can publish entry guards without symbolic
    /// execution of arbitrary operations. Other dimensions retain the ordinary
    /// conservative summary; unsupported control flow discards this precision.
    fn inferEntryChoiceOutputGuards(self: *Infer, function_id: graph_mod.GlobalFunctionId, summary: facts.SafetySummary, complete: *bool) ![]const facts.GuardedSafetyEffects {
        const function = self.graph.function(function_id);
        if (function.input.start + function.input.len > self.graph.fields.items.len) return &.{};
        const output_facts = try self.allocator.alloc(facts.ValueEffect, summary.outputs.len);
        @memset(output_facts, .{});
        const initialized = try self.allocator.alloc(bool, summary.outputs.len);
        @memset(initialized, false);
        var flow = EntryOutputFlow{ .outputs = output_facts, .initialized = initialized };
        var guards: std.ArrayList(facts.GuardedSafetyEffects) = .empty;
        defer guards.deinit(self.allocator);
        if (!try self.inferEntryOutputBlock(function_id, function.body.?, &flow, summary, &guards)) return &.{};
        if (flow.reachable) try self.recordEntryOutputGuard(function_id, flow, summary, &guards);
        // Avoid publishing a duplicate unconditional record for simple bodies.
        var conditional = false;
        for (guards.items) |guard| conditional = conditional or guard.conditions.terms.len != 0;
        if (!conditional) return &.{};
        complete.* = true;
        return guards.toOwnedSlice(self.allocator);
    }

    fn recordEntryOutputGuard(self: *Infer, function: graph_mod.GlobalFunctionId, flow: EntryOutputFlow, summary: facts.SafetySummary, guards: *std.ArrayList(facts.GuardedSafetyEffects)) !void {
        if (flow.conditions.impossible) return;
        for (flow.initialized) |initialized| if (!initialized) return;
        const conditions = try @import("choice_conditions.zig").conjoin(self.allocator, flow.conditions, try contracts.knownOutputConditions(self.allocator, flow.outputs));
        // Keep one complete approximation for each established entry relation.
        // Multiple exits with the same relation must join their output facts.
        for (guards.items) |guarded| if (guarded.conditions.eql(conditions)) {
            const effects = @constCast(guarded.effects);
            const outputs = try self.allocator.dupe(facts.ValueEffect, effects.outputs);
            const fields = self.graph.function(function).output;
            for (outputs, flow.outputs, 0..) |*output, other, index| {
                const ty = if (index < fields.len) self.graph.fields.items[fields.start + index].ty else null;
                output.* = try self.joinStorageAlternatives(ty, output.*, other);
            }
            effects.outputs = outputs;
            return;
        };
        const effects = try self.allocator.create(facts.SafetySummary);
        effects.* = summary;
        effects.guarded_effects = &.{};
        effects.outputs = try self.allocator.dupe(facts.ValueEffect, flow.outputs);
        try guards.append(self.allocator, .{ .conditions = conditions, .effects = effects });
    }

    fn entryOutputExpressionSafe(self: *Infer, value: graph_mod.GlobalNodeId) bool {
        return switch (self.graph.node(value).content) {
            .binding_use, .int_literal, .float_literal, .char_literal, .bool_literal => true,
            .dereference => |read| self.entryOutputExpressionSafe(read.pointer),
            .denied_implicit_copy, .move_value => |child| self.entryOutputExpressionSafe(child),
            .choice_payload_access => |access| self.entryOutputExpressionSafe(access.value),
            .struct_field_access => |access| self.entryOutputExpressionSafe(access.value),
            .choice_literal => |literal| if (literal.payload) |child| self.entryOutputExpressionSafe(child) else true,
            .struct_value_literal => |literal| blk: {
                for (self.graph.value_fields.items[literal.fields.start..][0..literal.fields.len]) |field|
                    if (!self.entryOutputExpressionSafe(field.value)) break :blk false;
                break :blk true;
            },
            else => false,
        };
    }

    fn entryConditionExpressionSafe(self: *Infer, node_id: graph_mod.GlobalNodeId) bool {
        if (self.entryOutputExpressionSafe(node_id)) return true;
        return switch (self.graph.node(node_id).content) {
            .comparison => |op| self.entryConditionExpressionSafe(op.left) and self.entryConditionExpressionSafe(op.right),
            .logical_operation => |op| self.entryConditionExpressionSafe(op.left) and self.entryConditionExpressionSafe(op.right),
            else => false,
        };
    }

    fn entryOutputSuffixSafe(self: *Infer, node_id: graph_mod.GlobalNodeId) bool {
        return switch (self.graph.node(node_id).content) {
            .return_statement => |ret| ret.expression == null and ret.cleanup.len == 0,
            .auto_deinit_binding => |id| blk: {
                if (self.cleanup) |active| if (!active.roots.contains(id)) break :blk true;
                const cleanup = self.graph.auto_deinits.items[@intFromEnum(id)];
                break :blk cleanup.deinit_fn == null and cleanup.fields.len == 0;
            },
            else => false,
        };
    }

    fn inferEntryOutputBlock(self: *Infer, function_id: graph_mod.GlobalFunctionId, block_id: graph_mod.GlobalBlockId, flow: *EntryOutputFlow, summary: facts.SafetySummary, guards: *std.ArrayList(facts.GuardedSafetyEffects)) anyerror!bool {
        const block = self.graph.blocks.items[@intFromEnum(block_id)];
        const nodes = self.graph.node_refs.items[block.nodes.start..][0..block.nodes.len];
        // Source blocks identify their last statement as ret_val too. Its
        // ordered effects are handled below; an independent expression result
        // would require a separate proof before this precision can apply.
        if (block.ret_val) |value| if (std.mem.indexOfScalar(graph_mod.GlobalNodeId, nodes, value) == null) return false;
        for (self.graph.node_refs.items[block.nodes.start..][0..block.nodes.len]) |node_id| {
            if (!flow.reachable) {
                if (!self.entryOutputSuffixSafe(node_id)) return false;
                continue;
            }
            switch (self.graph.node(node_id).content) {
                .binding_declaration => |binding| {
                    const record = self.graph.binding(binding);
                    if (record.initialization) |value| if (!record.deferred_initialization and !self.entryOutputExpressionSafe(value)) return false;
                },
                .assignment => |assignment| {
                    const output = self.outputIndex(function_id, assignment.binding) orelse return false;
                    if (!self.entryOutputExpressionSafe(assignment.value)) return false;
                    // Reassigning an output remains conservative: another
                    // branch may already have established a different value.
                    if (flow.initialized[output]) return false;
                    flow.outputs[output] = try self.inferExpression(function_id, assignment.value);
                    flow.initialized[output] = true;
                },
                .if_statement => |statement| {
                    if (!self.entryConditionExpressionSafe(statement.condition)) return false;
                    var left = try flow.clone(self.allocator);
                    if (!try self.inferEntryOutputBlock(function_id, statement.then_block, &left, summary, guards)) return false;
                    var right = try flow.clone(self.allocator);
                    if (statement.else_block) |child| {
                        if (!try self.inferEntryOutputBlock(function_id, child, &right, summary, guards)) return false;
                    }
                    for ([_]EntryOutputFlow{ left, right }) |branch| if (branch.reachable) {
                        for (branch.initialized) |initialized| if (!initialized) return false;
                        try self.recordEntryOutputGuard(function_id, branch, summary, guards);
                    };
                    flow.reachable = false;
                },
                .switch_statement => |switch_id| {
                    const statement = self.graph.switches.items[@intFromEnum(switch_id)];
                    const paths = try self.inferInputPaths(function_id, statement.expression);
                    if (paths.len != 1 or paths[0].storage_domain != null) return false;
                    for (paths[0].projections) |projection| if (projection == .dynamic_index) return false;
                    const ty = self.inputPathType(function_id, paths[0]) orelse return false;
                    if (types.variants(self.graph, ty) == null or !statement.exhaustive or statement.default_block != null) return false;
                    for (self.graph.switch_cases.items[statement.cases.start..][0..statement.cases.len]) |case| {
                        const variant = self.variantIndex(ty, case.variant) orelse return false;
                        var branch = try flow.clone(self.allocator);
                        // Summary input paths address a reference's referent;
                        // selector coordinates explicitly distinguish its slot.
                        const input_type = self.graph.fields.items[self.graph.function(function_id).input.start + paths[0].input_index].ty;
                        const selector_path = if (self.graph.semanticType(input_type) == .pointer)
                            try std.mem.concat(self.allocator, facts.Projection, &.{ &.{.dereference}, paths[0].projections })
                        else
                            paths[0].projections;
                        branch.conditions = try @import("choice_conditions.zig").conjoin(self.allocator, flow.conditions, try @import("choice_conditions.zig").normalize(self.allocator, &.{.{ .subject = .entry_input, .index = paths[0].input_index, .projections = selector_path, .variant_index = variant }}));
                        if (!try self.inferEntryOutputBlock(function_id, case.body, &branch, summary, guards)) return false;
                        if (branch.reachable) {
                            // A suffix after the switch needs a general
                            // control-flow join; retain only terminal selections.
                            var terminal = true;
                            for (branch.initialized) |initialized| terminal = terminal and initialized;
                            if (!terminal) return false;
                            try self.recordEntryOutputGuard(function_id, branch, summary, guards);
                        }
                    }
                    // Only final cleanup or bare returns may follow this
                    // selection. An intervening effect loses the relation.
                    flow.reachable = false;
                },
                .code_block => |child| if (!try self.inferEntryOutputBlock(function_id, child, flow, summary, guards)) return false,
                .return_statement => |ret| {
                    if (ret.expression != null or ret.cleanup.len != 0) return false;
                    try self.recordEntryOutputGuard(function_id, flow.*, summary, guards);
                    flow.reachable = false;
                },
                .abort_statement => {
                    flow.reachable = false;
                    return true;
                },
                .auto_deinit_binding => |id| {
                    if (self.cleanup) |active| if (!active.roots.contains(id)) continue;
                    const cleanup = self.graph.auto_deinits.items[@intFromEnum(id)];
                    if (cleanup.deinit_fn != null or cleanup.fields.len != 0) return false;
                },
                else => return false,
            }
        }
        return true;
    }

    fn bindingEffect(self: *Infer, effect: facts.ValueEffect) !*const facts.ValueEffect {
        if (facts.isEmptyValue(effect)) return &facts.empty_value_effect;
        const stored = try self.allocator.create(facts.ValueEffect);
        stored.* = effect;
        return stored;
    }

    fn joinBindingEffects(self: *Infer, binding: graph_mod.GlobalBindingId, left: *const facts.ValueEffect, right: *const facts.ValueEffect) !*const facts.ValueEffect {
        if (left == right or summaries.valueEffectEql(left.*, right.*)) return left;
        return self.bindingEffect(try self.joinStorageAlternatives(self.graph.binding(binding).ty, left.*, right.*));
    }

    // Branches share immutable effect payloads, but retain independent output
    // vectors. Joining alternatives must not discard an earlier branch's loans.
    const OutputAlternatives = struct {
        const Bindings = std.AutoHashMap(graph_mod.GlobalBindingId, *const facts.ValueEffect);
        allocator: std.mem.Allocator,
        entry_bindings: Bindings,
        joined_bindings: ?Bindings = null,
        original: ?[]facts.ValueEffect = null,
        joined: ?[]facts.ValueEffect = null,
        has_joined: bool = false,

        fn init(infer: *Infer, outputs: ?[]facts.ValueEffect) !OutputAlternatives {
            const allocator = infer.allocator;
            var entry = try infer.bindings.cloneWithAllocator(allocator);
            errdefer entry.deinit();
            const values = outputs orelse return .{ .allocator = allocator, .entry_bindings = entry };
            const original = try allocator.dupe(facts.ValueEffect, values);
            errdefer allocator.free(original);
            const joined = try allocator.alloc(facts.ValueEffect, values.len);
            @memset(joined, .{});
            return .{ .allocator = allocator, .entry_bindings = entry, .original = original, .joined = joined };
        }
        fn deinit(self: *OutputAlternatives) void {
            self.entry_bindings.deinit();
            if (self.joined_bindings) |*bindings| bindings.deinit();
            if (self.joined) |values| self.allocator.free(values);
            if (self.original) |values| self.allocator.free(values);
        }
        fn reset(self: *OutputAlternatives, infer: *Infer, outputs: ?[]facts.ValueEffect) !void {
            const entry = try self.entry_bindings.cloneWithAllocator(infer.bindings.allocator);
            infer.bindings.deinit();
            infer.bindings = entry;
            if (outputs) |values| @memcpy(values, self.original.?);
        }
        fn retain(self: *OutputAlternatives, infer: *Infer, function: graph_mod.GlobalFunctionId, outputs: ?[]facts.ValueEffect) !void {
            if (self.joined_bindings) |*joined| {
                var entries = infer.bindings.iterator();
                while (entries.next()) |entry| {
                    const binding = entry.key_ptr.*;
                    const slot = try joined.getOrPut(binding);
                    slot.value_ptr.* = if (slot.found_existing)
                        try infer.joinBindingEffects(binding, slot.value_ptr.*, entry.value_ptr.*)
                    else
                        entry.value_ptr.*;
                }
            } else self.joined_bindings = try infer.bindings.cloneWithAllocator(self.allocator);
            const values = outputs orelse return;
            if (!self.has_joined) {
                @memcpy(self.joined.?, values);
                self.has_joined = true;
                return;
            }
            const signature = infer.graph.function(function);
            for (self.joined.?, values, 0..) |*joined, value, index| {
                const ty = if (index < signature.output_bindings.len)
                    infer.graph.binding(infer.graph.binding_refs.items[signature.output_bindings.start + index]).ty
                else
                    null;
                joined.* = try infer.joinStorageAlternatives(ty, joined.*, value);
            }
        }
        fn finish(self: *OutputAlternatives, infer: *Infer, outputs: ?[]facts.ValueEffect) !void {
            if (self.joined_bindings) |bindings| {
                const joined = try bindings.cloneWithAllocator(infer.bindings.allocator);
                infer.bindings.deinit();
                infer.bindings = joined;
            }
            if (outputs) |values| @memcpy(values, if (self.has_joined) self.joined.? else self.original.?);
        }
    };

    fn immediatelyAborts(self: *const Infer, id: graph_mod.GlobalBlockId) bool {
        const block = self.graph.blocks.items[@intFromEnum(id)];
        if (block.nodes.len == 0) return false;
        return self.graph.node(self.graph.node_refs.items[block.nodes.start]).content == .abort_statement;
    }

    fn applyLocalCallReplacements(self: *Infer, function_id: graph_mod.GlobalFunctionId, callee: graph_mod.GlobalFunctionId, input: graph_mod.GlobalNodeId, call_node: graph_mod.GlobalNodeId, outputs: ?[]facts.ValueEffect) anyerror!void {
        const summary = self.engine.summaryFor(callee) orelse return;
        if (summary.input_post_states.len == 0) return;
        const arguments = self.structArguments(input) orelse return;
        // Replacement facts describe possible new local values;
        // preserved cleanup facts do not describe replacements.
        const Replacement = struct { target: graph_mod.GlobalNodeId, path: []const facts.Projection, value: facts.ValueEffect };
        var replacements: std.ArrayList(Replacement) = .empty;
        defer replacements.deinit(self.allocator);
        var buffer: [4]ArgumentFacts = undefined;
        var context = try SubstitutionContext.init(self, function_id, arguments, &buffer);
        defer context.deinit(&buffer);
        const signature = self.graph.function(callee);
        for (summary.input_post_states) |*post| {
            if (post.initialization == .preserved or (post.initializedness != .initialized and post.initializedness != .maybe_initialized) or post.target.storage_domain != null or post.target.input_index >= arguments.len) continue;
            const selected = @import("access_bounds.zig").selectedType(self.graph, signature, post.target) catch continue;
            if (!self.tracksLocalContents(selected.ty)) continue;
            const parameter = self.graph.fields.items[signature.input.start + post.target.input_index].ty;
            if (self.graph.semanticType(parameter) != .pointer) continue;
            const argument = arguments[post.target.input_index].value;
            const targets = try self.localMutationCandidates(argument, 0);
            if (targets.len == 0) continue;
            const exact_targets = try self.localAddressTargets(argument);
            const rebased = try self.rebaseFreshSources(post.value, call_node);
            const value = try self.substituteOutputInContext(rebased, null, &context);
            for (targets) |target| {
                var updated = value;
                if (exact_targets.len != 1 or targets.len != 1 or post.initialization != .definite or post.initializedness != .initialized) {
                    // A possible replacement retains the entry alternative.
                    // Capture it before publishing any replacement from this call.
                    var previous = try self.inferCurrentExpression(function_id, target);
                    for (post.target.projections) |projection|
                        previous = try self.projectValueEffect(previous, projection);
                    updated = try self.joinStorageAlternatives(selected.ty, previous, value);
                }
                try replacements.append(self.allocator, .{ .target = target, .path = post.target.projections, .value = updated });
            }
        }
        for (replacements.items) |replacement|
            try self.storeSelectedValueEffect(function_id, replacement.target, replacement.path, replacement.value, outputs, .locals_and_outputs);
    }

    fn tracksLocalContents(self: *Infer, ty: ?graph_mod.GlobalTypeId) bool {
        const known = ty orelse return false;
        // Address and receipt bits can carry storage evidence despite their
        // scalar layout. Writing them must update the local value recipe.
        return self.isNumericContents(known) or self.typeContainsPointer(known) or types.hasDestructor(self.graph, known);
    }

    const EvaluatedValue = struct {
        value: facts.ValueEffect,
        input_paths: ?[]const facts.InputPath = null,
        addresses: ?[]const graph_mod.GlobalNodeId = null,
        mutation_targets: ?[]const graph_mod.GlobalNodeId = null,
    };
    const EvaluatedValues = std.AutoHashMap(graph_mod.GlobalNodeId, EvaluatedValue);

    fn evaluateExpression(self: *Infer, function: graph_mod.GlobalFunctionId, node: graph_mod.GlobalNodeId, outputs: ?[]facts.ValueEffect) anyerror!facts.ValueEffect {
        const evaluated = self.evaluated_values.?;
        if (evaluated.get(node)) |entry| return entry.value;
        const content = self.graph.node(node).content;
        switch (content) {
            // Literal scalars have neither effects nor snapshots that can
            // diverge from the store. Keep large numeric literals sparse.
            .int_literal, .float_literal, .bool_literal => return .{},
            .value_sequence, .replacement => |block| {
                var result: facts.ValueEffect = .{};
                try self.inferBlockWithResult(function, block, outputs, &result);
                try self.rememberEvaluatedValue(evaluated, function, node, result);
                return result;
            },
            .function_call => |call| {
                if (call.callee_value) |value| _ = try self.evaluateExpression(function, value, outputs);
                _ = try self.evaluateExpression(function, call.input, outputs);
            },
            .virtual_call => |id| {
                const call = self.graph.virtual_calls.items[@intFromEnum(id)];
                _ = try self.evaluateExpression(function, call.handle, outputs);
                _ = try self.evaluateExpression(function, call.input, outputs);
            },
            .struct_value_literal => |literal| for (self.graph.value_fields.items[literal.fields.start..][0..literal.fields.len]) |field| {
                _ = try self.evaluateExpression(function, field.value, outputs);
            },
            inline .list_literal, .array_literal => |literal| for (self.graph.node_refs.items[literal.elements.start..][0..literal.elements.len]) |value| {
                _ = try self.evaluateExpression(function, value, outputs);
            },
            .move_value, .denied_implicit_copy, .address_of => |value| {
                _ = try self.evaluateExpression(function, value, outputs);
            },
            .dereference => |read| _ = try self.evaluateExpression(function, read.pointer, outputs),
            .struct_field_access => |field| _ = try self.evaluateExpression(function, field.value, outputs),
            .choice_payload_access => |payload| _ = try self.evaluateExpression(function, payload.value, outputs),
            .choice_literal => |literal| if (literal.payload) |payload| {
                _ = try self.evaluateExpression(function, payload, outputs);
            },
            .explicit_cast => |cast| _ = try self.evaluateExpression(function, cast.value, outputs),
            .array_index => |index| {
                _ = try self.evaluateExpression(function, index.array_ptr, outputs);
                _ = try self.evaluateExpression(function, index.index, outputs);
            },
            .virtualize => |id| _ = try self.evaluateExpression(function, self.graph.virtualizes.items[@intFromEnum(id)].value, outputs),
            .error_propagation => |id| _ = try self.evaluateExpression(function, self.graph.error_propagations.items[@intFromEnum(id)].errable_value, outputs),
            .binary_operation => |op| {
                _ = try self.evaluateExpression(function, op.left, outputs);
                _ = try self.evaluateExpression(function, op.right, outputs);
            },
            .comparison => |op| {
                _ = try self.evaluateExpression(function, op.left, outputs);
                _ = try self.evaluateExpression(function, op.right, outputs);
            },
            .logical_operation => |op| {
                _ = try self.evaluateExpression(function, op.left, outputs);
                try self.evaluateOptionalExpression(function, op.right, outputs);
            },
            .nullable_unwrap_or => |id| {
                const unwrap = self.graph.nullable_unwraps.items[@intFromEnum(id)];
                _ = try self.evaluateExpression(function, unwrap.nullable_value, outputs);
                try self.evaluateOptionalExpression(function, unwrap.fallback_value, outputs);
            },
            else => {},
        }
        const value = try self.inferExpression(function, node);
        try self.rememberEvaluatedValue(evaluated, function, node, value);
        if (content == .function_call and content.function_call.callee_value == null) {
            const call = content.function_call;
            if (primitive_transfer.forPrimitive(self.graph.function(call.callee).safety_primitive).input == .relocate) {
                if (self.structArguments(call.input)) |arguments| if (arguments.len == 2) {
                    const relocated = (try self.localPointeeEffect(function, arguments[0].value)) orelse
                        try self.inferOpaqueRead(function, node, arguments[0].value, null, try self.inferExpression(function, arguments[0].value));
                    for (try self.localAddressTargets(arguments[1].value)) |target|
                        try self.storeSelectedValueEffect(function, target, &.{}, try self.withOwnershipTransfer(relocated), outputs, .locals_and_outputs);
                };
            } else try self.applyLocalCallReplacements(function, call.callee, call.input, node, outputs);
        }
        return value;
    }

    fn rememberEvaluatedValue(self: *Infer, evaluated: *EvaluatedValues, function: graph_mod.GlobalFunctionId, node: graph_mod.GlobalNodeId, value: facts.ValueEffect) !void {
        var entry: EvaluatedValue = .{ .value = value };
        if (self.graph.node(node).ty) |ty| if (self.graph.semanticType(ty) == .pointer) {
            entry.addresses = try self.localAddressTargets(node);
            entry.mutation_targets = try self.localMutationCandidates(node, 0);
            entry.input_paths = try self.inferInputPaths(function, node);
        };
        try evaluated.put(node, entry);
    }

    fn evaluateOptionalExpression(self: *Infer, function: graph_mod.GlobalFunctionId, node: graph_mod.GlobalNodeId, outputs: ?[]facts.ValueEffect) !void {
        var alternatives = try OutputAlternatives.init(self, outputs);
        defer alternatives.deinit();
        try alternatives.retain(self, function, outputs);
        _ = try self.evaluateExpression(function, node, outputs);
        try alternatives.retain(self, function, outputs);
        try alternatives.finish(self, outputs);
    }

    fn inferBlock(
        self: *Infer,
        function_id: graph_mod.GlobalFunctionId,
        block_id: graph_mod.GlobalBlockId,
        outputs: ?[]facts.ValueEffect,
    ) anyerror!void {
        return self.inferBlockWithResult(function_id, block_id, outputs, null);
    }

    fn inferBlockWithResult(
        self: *Infer,
        function_id: graph_mod.GlobalFunctionId,
        block_id: graph_mod.GlobalBlockId,
        outputs: ?[]facts.ValueEffect,
        result: ?*facts.ValueEffect,
    ) anyerror!void {
        const block = self.graph.blocks.items[@intFromEnum(block_id)];
        const nodes = self.graph.node_refs.items[block.nodes.start..][0..block.nodes.len];
        var evaluated = EvaluatedValues.init(self.allocator);
        defer evaluated.deinit();
        const enclosing_evaluation = self.evaluated_values;
        self.evaluated_values = &evaluated;
        defer self.evaluated_values = enclosing_evaluation;
        for (nodes) |node_id| {
            try self.cancellation.check();
            const node = self.graph.node(node_id);
            switch (node.content) {
                .binding_declaration => |binding| {
                    const initialization = self.graph.binding(binding).initialization orelse continue;
                    const effect = try self.evaluateExpression(function_id, initialization, outputs);
                    const candidates = try self.localMutationCandidates(initialization, 0);
                    try self.local_mutation_candidates.put(binding, candidates);
                    try self.local_address_bindings.put(binding, try self.localAddressTargets(initialization));
                    try self.bindings.put(binding, try self.bindingEffect(effect));
                    try self.place_bindings.put(binding, try self.inferInputPaths(function_id, initialization));
                    try self.retainAccessTargets(binding, try self.accessTargets(function_id, initialization));
                },
                .assignment => |assignment| {
                    const effect = try self.evaluateExpression(function_id, assignment.value, outputs);
                    var mutation_values = std.array_list.Managed(LocalMutationProjection).init(self.allocator);
                    defer mutation_values.deinit();
                    try self.collectProjectedMutationValues(assignment.binding, &.{}, assignment.value, &.{}, self.graph.binding(assignment.binding).ty, &mutation_values, 0);
                    try self.local_mutation_projections.appendSlice(mutation_values.items);
                    if (self.outputIndex(function_id, assignment.binding)) |output_index| {
                        if (outputs) |values| values[output_index] = if (values[output_index].variants.len != 0 or effect.variants.len != 0)
                            try self.mergeValueEffects(values[output_index], effect)
                        else
                            effect;
                    } else {
                        var candidates = std.array_list.Managed(graph_mod.GlobalNodeId).init(self.allocator);
                        try candidates.appendSlice(self.local_mutation_candidates.get(assignment.binding) orelse &.{});
                        for (try self.localMutationCandidates(assignment.value, 0)) |target|
                            if (std.mem.indexOfScalar(graph_mod.GlobalNodeId, candidates.items, target) == null) try candidates.append(target);
                        try self.local_mutation_candidates.put(assignment.binding, try candidates.toOwnedSlice());
                        const targets = try self.localAddressTargets(assignment.value);
                        var joined = std.array_list.Managed(graph_mod.GlobalNodeId).init(self.allocator);
                        try joined.appendSlice(self.local_address_bindings.get(assignment.binding) orelse &.{});
                        for (targets) |target| {
                            if (std.mem.indexOfScalar(graph_mod.GlobalNodeId, joined.items, target) == null) try joined.append(target);
                        }
                        try self.local_address_bindings.put(assignment.binding, try joined.toOwnedSlice());
                        try self.bindings.put(assignment.binding, try self.bindingEffect(effect));
                        try self.place_bindings.put(assignment.binding, try self.inferInputPaths(function_id, assignment.value));
                        try self.retainAccessTargets(assignment.binding, try self.accessTargets(function_id, assignment.value));
                    }
                },
                .struct_field_store => |store| {
                    // Resolve the destination before RHS inference can retarget
                    // a local alias. One selected value feeds every possible
                    // destination; never replay its opaque effects per target.
                    _ = try self.evaluateExpression(function_id, store.struct_ptr, outputs);
                    const targets = try self.localAddressTargets(store.struct_ptr);
                    const ty = self.graph.node(store.value).ty;
                    const tracked = self.tracksLocalContents(ty);
                    const value = try self.evaluateExpression(function_id, store.value, outputs);
                    if (!tracked and !try self.hasOutputDestination(function_id, targets, outputs)) continue;
                    for (targets) |target| {
                        const path = &[_]facts.Projection{.{ .field = store.field_index }};
                        if (tracked) try self.retainProjectedMutationValue(target, path, store.value);
                        var updated = value;
                        if (tracked and targets.len != 1) {
                            const previous = try self.projectValueEffect(try self.inferExpression(function_id, target), path[0]);
                            updated = try self.joinStorageAlternatives(ty, previous, value);
                        }
                        try self.storeSelectedValueEffect(function_id, target, path, updated, outputs, if (tracked) .locals_and_outputs else .outputs);
                    }
                },
                .array_store => |store| {
                    _ = try self.evaluateExpression(function_id, store.array_ptr, outputs);
                    const targets = try self.arrayStorageTargets(store.array_ptr);
                    _ = try self.evaluateExpression(function_id, store.index, outputs);
                    const projection: facts.Projection = if (self.staticIndex(store.index)) |index| .{ .static_index = index } else .dynamic_index;
                    const ty = self.graph.node(store.value).ty;
                    const tracked = projection == .static_index and self.tracksLocalContents(ty);
                    const value = try self.evaluateExpression(function_id, store.value, outputs);
                    if (!tracked and !try self.hasOutputDestination(function_id, targets, outputs)) continue;
                    for (targets) |target| {
                        const updated = if (tracked and targets.len != 1)
                            try self.joinStorageAlternatives(ty, try self.projectValueEffect(try self.inferExpression(function_id, target), projection), value)
                        else
                            value;
                        try self.storeSelectedValueEffect(function_id, target, &.{projection}, updated, outputs, if (tracked) .locals_and_outputs else .outputs);
                    }
                },
                .pointer_assignment => |store| {
                    _ = try self.evaluateExpression(function_id, store.pointer, outputs);
                    const targets = try self.localAddressTargets(store.pointer);
                    const ty = self.graph.node(store.value).ty;
                    const tracked = self.tracksLocalContents(ty);
                    const value = try self.evaluateExpression(function_id, store.value, outputs);
                    if (!tracked and !try self.hasOutputDestination(function_id, targets, outputs)) continue;
                    for (targets) |target| {
                        if (tracked) try self.retainProjectedMutationValue(target, &.{}, store.value);
                        const updated = if (tracked and targets.len != 1)
                            try self.joinStorageAlternatives(ty, try self.inferExpression(function_id, target), value)
                        else
                            value;
                        try self.storeSelectedValueEffect(function_id, target, &.{}, updated, outputs, if (tracked) .locals_and_outputs else .outputs);
                    }
                },
                .if_statement => |statement| {
                    _ = try self.evaluateExpression(function_id, statement.condition, outputs);
                    if (@import("finite_dataflow.zig").constantCondition(self.graph, statement.condition)) |take| {
                        if (if (take) statement.then_block else statement.else_block) |child|
                            try self.inferBlock(function_id, child, outputs);
                        continue;
                    }
                    var alternatives = try OutputAlternatives.init(self, outputs);
                    defer alternatives.deinit();
                    try self.inferBlock(function_id, statement.then_block, outputs);
                    if (!self.immediatelyAborts(statement.then_block)) try alternatives.retain(self, function_id, outputs);
                    try alternatives.reset(self, outputs);
                    if (statement.else_block) |child| {
                        try self.inferBlock(function_id, child, outputs);
                        if (!self.immediatelyAborts(child)) try alternatives.retain(self, function_id, outputs);
                    } else try alternatives.retain(self, function_id, outputs);
                    try alternatives.finish(self, outputs);
                },
                inline .while_statement, .for_statement => |statement| {
                    var alternatives = try OutputAlternatives.init(self, outputs);
                    defer alternatives.deinit();
                    try alternatives.retain(self, function_id, outputs);
                    try self.inferBlock(function_id, statement.body, outputs);
                    try alternatives.retain(self, function_id, outputs);
                    try alternatives.finish(self, outputs);
                },
                .switch_statement => |switch_id| {
                    const statement = self.graph.switches.items[@intFromEnum(switch_id)];
                    const choice = try self.evaluateExpression(function_id, statement.expression, outputs);
                    var alternatives = try OutputAlternatives.init(self, outputs);
                    defer alternatives.deinit();
                    for (self.graph.switch_cases.items[statement.cases.start..][0..statement.cases.len]) |case| {
                        try alternatives.reset(self, outputs);
                        if (case.payload_binding) |binding| {
                            const ty = self.graph.node(statement.expression).ty orelse continue;
                            const wanted = self.variantIndex(ty, case.variant) orelse continue;
                            const payload = try self.projectValueEffect(choice, .{ .variant = wanted });
                            try self.bindings.put(binding, try self.bindingEffect(payload));
                        }
                        try self.inferBlock(function_id, case.body, outputs);
                        if (!self.immediatelyAborts(case.body)) try alternatives.retain(self, function_id, outputs);
                    }
                    if (statement.default_block) |child| {
                        try alternatives.reset(self, outputs);
                        try self.inferBlock(function_id, child, outputs);
                        if (!self.immediatelyAborts(child)) try alternatives.retain(self, function_id, outputs);
                    } else if (!statement.exhaustive) {
                        try alternatives.reset(self, outputs);
                        try alternatives.retain(self, function_id, outputs);
                    }
                    try alternatives.finish(self, outputs);
                },
                .code_block => |child| try self.inferBlock(function_id, child, outputs),
                else => _ = try self.evaluateExpression(function_id, node_id, outputs),
            }
        }
        if (result) |effect| if (block.ret_val) |value| {
            effect.* = try self.evaluateExpression(function_id, value, outputs);
        };
    }

    const CapabilitySource = union(enum) { input: facts.InputPath, fresh: facts.FreshEffectSource };
    const CapabilityConflict = struct { first: CapabilitySource, second: CapabilitySource };
    const CapabilityCount = struct { source: CapabilitySource, minimum: u2, maximum: u2, requires_authorization: bool = false };
    const CapabilityFlow = struct {
        conflicts: std.array_list.Managed(CapabilityConflict),
        counts: std.array_list.Managed(CapabilityCount),
        addresses: std.AutoHashMap(graph_mod.GlobalBindingId, []const graph_mod.GlobalNodeId),
        calls: std.AutoArrayHashMapUnmanaged(graph_mod.GlobalNodeId, void),
        bindings: std.AutoHashMap(graph_mod.GlobalBindingId, *const facts.ValueEffect),
        reachable: bool = true,

        fn init(allocator: std.mem.Allocator) CapabilityFlow {
            return .{ .conflicts = .init(allocator), .counts = .init(allocator), .bindings = .init(allocator), .calls = .empty, .addresses = .init(allocator) };
        }
        fn deinit(self: *CapabilityFlow) void {
            self.calls.deinit(self.counts.allocator);
            self.counts.deinit();
            self.conflicts.deinit();
            self.bindings.deinit();
            self.addresses.deinit();
        }
        fn clone(self: *const CapabilityFlow, allocator: std.mem.Allocator) !CapabilityFlow {
            var result = CapabilityFlow.init(allocator);
            errdefer result.deinit();
            try result.counts.appendSlice(self.counts.items);
            try result.conflicts.appendSlice(self.conflicts.items);
            result.bindings = try self.bindings.cloneWithAllocator(allocator);
            result.calls = try self.calls.clone(allocator);
            result.addresses = try self.addresses.cloneWithAllocator(allocator);
            result.reachable = self.reachable;
            return result;
        }
    };

    fn capability_source_equal(self: *Infer, left: CapabilitySource, right: CapabilitySource) bool {
        if (std.meta.activeTag(left) != std.meta.activeTag(right)) return false;
        return switch (left) {
            .input => |path| self.inputPathEqual(path, right.input),
            .fresh => |source| source == right.fresh,
        };
    }

    fn add_capability_count(self: *Infer, flow: *CapabilityFlow, source: CapabilitySource, minimum: u2, maximum: u2) !void {
        for (flow.counts.items) |*count| if (self.capability_source_equal(count.source, source)) {
            count.minimum = @intCast(@min(@as(u3, count.minimum) + minimum, 2));
            count.maximum = @intCast(@min(@as(u3, count.maximum) + maximum, 2));
            return;
        };
        try flow.counts.append(.{ .source = source, .minimum = minimum, .maximum = maximum });
    }

    fn require_capability_source(self: *Infer, flow: *CapabilityFlow, source: CapabilitySource) !void {
        for (flow.counts.items) |*count| if (self.capability_source_equal(count.source, source)) {
            count.requires_authorization = true;
            return;
        };
        try flow.counts.append(.{ .source = source, .minimum = 0, .maximum = 0, .requires_authorization = true });
    }

    fn join_capability_flows(self: *Infer, output: *CapabilityFlow, left: *const CapabilityFlow, right: *const CapabilityFlow) !void {
        var joined = CapabilityFlow.init(self.allocator);
        errdefer joined.deinit();
        for (left.counts.items) |count| {
            var next = count;
            var found = false;
            for (right.counts.items) |other| if (self.capability_source_equal(count.source, other.source)) {
                next.minimum = @min(count.minimum, other.minimum);
                next.maximum = @max(count.maximum, other.maximum);
                next.requires_authorization = count.requires_authorization or other.requires_authorization;
                found = true;
                break;
            };
            if (!found) next.minimum = 0;
            try joined.counts.append(next);
        }
        for (right.counts.items) |count| {
            var found = false;
            for (left.counts.items) |other| if (self.capability_source_equal(count.source, other.source)) {
                found = true;
                break;
            };
            if (!found) {
                var next = count;
                next.minimum = 0;
                try joined.counts.append(next);
            }
        }
        try joined.conflicts.appendSlice(left.conflicts.items);
        for (right.conflicts.items) |conflict| try self.record_capability_conflict(&joined, conflict.first, conflict.second);
        var entries = left.bindings.iterator();
        while (entries.next()) |entry| try joined.bindings.put(entry.key_ptr.*, entry.value_ptr.*);
        entries = right.bindings.iterator();
        while (entries.next()) |entry| {
            const value = if (joined.bindings.get(entry.key_ptr.*)) |previous|
                try self.joinBindingEffects(entry.key_ptr.*, previous, entry.value_ptr.*)
            else
                entry.value_ptr.*;
            try joined.bindings.put(entry.key_ptr.*, value);
        }
        var addresses = left.addresses.iterator();
        while (addresses.next()) |entry| try joined.addresses.put(entry.key_ptr.*, entry.value_ptr.*);
        addresses = right.addresses.iterator();
        while (addresses.next()) |entry| {
            var targets = std.array_list.Managed(graph_mod.GlobalNodeId).init(self.allocator);
            try targets.appendSlice(joined.addresses.get(entry.key_ptr.*) orelse &.{});
            for (entry.value_ptr.*) |target| if (std.mem.indexOfScalar(graph_mod.GlobalNodeId, targets.items, target) == null) {
                try targets.append(target);
            };
            try joined.addresses.put(entry.key_ptr.*, try targets.toOwnedSlice());
        }
        // A join can skip an evaluation only when every incoming path
        // already evaluated it. A one-sided cache entry is not proof.
        for (left.calls.keys()) |call| {
            if (right.calls.contains(call)) try joined.calls.put(self.allocator, call, {});
        }
        joined.reachable = left.reachable or right.reachable;
        output.deinit();
        output.* = joined;
    }

    fn join_capability_fallthrough(self: *Infer, output: *CapabilityFlow, left: *const CapabilityFlow, right: *const CapabilityFlow) !void {
        if (left.reachable != right.reachable) {
            const copied = try (if (left.reachable) left else right).clone(self.allocator);
            output.deinit();
            output.* = copied;
        } else try self.join_capability_flows(output, left, right);
    }

    fn capability_address_targets(self: *Infer, node: graph_mod.GlobalNodeId, flow: *CapabilityFlow) ![]const graph_mod.GlobalNodeId {
        return switch (self.graph.node(node).content) {
            .address_of => |value| self.allocator.dupe(graph_mod.GlobalNodeId, &.{value}),
            .value_sequence, .replacement => |block| blk: {
                const value = self.graph.blocks.items[@intFromEnum(block)].ret_val orelse break :blk &.{};
                break :blk try self.capability_address_targets(value, flow);
            },
            .binding_use => |binding| flow.addresses.get(binding) orelse &.{},
            .move_value, .denied_implicit_copy => |value| self.capability_address_targets(value, flow),
            else => &.{},
        };
    }

    fn storeCapabilityProjection(self: *Infer, function: graph_mod.GlobalFunctionId, target: graph_mod.GlobalNodeId, projection: facts.Projection, value: facts.ValueEffect, flow: *CapabilityFlow) anyerror!void {
        const previous = try self.capability_value(function, target, flow);
        const aggregate = try self.storeEffectProjection(previous, &.{projection}, value);
        try self.store_capability_target(function, target, aggregate, flow);
    }

    fn store_capability_target(self: *Infer, function: graph_mod.GlobalFunctionId, target: graph_mod.GlobalNodeId, value: facts.ValueEffect, flow: *CapabilityFlow) anyerror!void {
        switch (self.graph.node(target).content) {
            .binding_use => |binding| try flow.bindings.put(binding, try self.bindingEffect(value)),
            .struct_field_access => |field| try self.storeCapabilityProjection(function, field.value, .{ .field = field.field_index }, value, flow),
            .dereference => |read| {
                const targets = try self.capability_address_targets(read.pointer, flow);
                if (targets.len != 0) for (targets) |place| {
                    try self.store_capability_target(function, place, value, flow);
                } else try self.store_capability_target(function, read.pointer, value, flow);
            },
            else => {},
        }
    }

    /// Observe reference leaves, never recursively observe their referents.
    fn inputReferenceObservations(self: *Infer, effect: facts.ValueEffect, ty: graph_mod.GlobalTypeId, path: facts.InputPath, depth: usize) anyerror!facts.ValueEffect {
        if (depth > 64 or !self.typeContainsPointer(ty)) return effect;
        var result = effect;
        if (self.graph.semanticType(ty) == .pointer) {
            result.reference_relation = .{ .source = path };
            return result;
        }
        if (types.fields(self.graph, ty)) |fields| {
            const children = try self.allocator.alloc(facts.OutputFieldEffect, fields.len);
            for (self.graph.fields.items[fields.start..][0..fields.len], children, 0..) |field, *child, index| {
                const projection: facts.Projection = .{ .field = @intCast(index) };
                var selected = path;
                selected.projections = try self.appendProjection(path.projections, projection);
                const value = try self.allocator.create(facts.ValueEffect);
                value.* = try self.inputReferenceObservations(try self.projectValueEffect(effect, projection), field.ty, selected, depth + 1);
                child.* = .{ .index = @intCast(index), .value = value };
            }
            result.fields = children;
        }
        if (types.variants(self.graph, ty)) |variants| {
            const children = try self.allocator.alloc(facts.OutputVariantEffect, variants.len);
            for (self.graph.variants.items[variants.start..][0..variants.len], children, 0..) |variant, *child, index| {
                const projection: facts.Projection = .{ .variant = @intCast(index) };
                var selected = path;
                selected.projections = try self.appendProjection(path.projections, projection);
                const value = try self.allocator.create(facts.ValueEffect);
                value.* = if (variant.payload_type) |payload| try self.inputReferenceObservations(try self.projectValueEffect(effect, projection), payload, selected, depth + 1) else .{};
                child.* = .{ .index = @intCast(index), .value = value };
            }
            result.variants = children;
        }
        return result;
    }

    fn embeddedInputReference(self: *Infer, function_id: graph_mod.GlobalFunctionId, path: facts.InputPath) bool {
        const signature = self.graph.function(function_id);
        if (path.storage_domain != null or path.input_index >= signature.input_bindings.len) return false;
        const binding = self.graph.binding(self.graph.binding_refs.items[signature.input_bindings.start + path.input_index]);
        if (binding.mutability != .constant) return false;
        var ty = binding.ty;
        for (path.projections) |projection| {
            if (projection == .dereference and self.graph.semanticType(ty) == .pointer) {
                ty = self.graph.semanticType(ty).pointer.child;
                continue;
            }
            if (self.graph.semanticType(ty) == .pointer) return false;
            ty = switch (projection) {
                .field => |index| blk: {
                    const fields = types.fields(self.graph, ty) orelse return false;
                    if (index >= fields.len) return false;
                    break :blk self.graph.fields.items[fields.start + index].ty;
                },
                .variant => |index| blk: {
                    const variants = types.variants(self.graph, ty) orelse return false;
                    if (index >= variants.len) return false;
                    break :blk self.graph.variants.items[variants.start + index].payload_type orelse return false;
                },
                else => return false,
            };
        }
        return self.graph.semanticType(ty) == .pointer;
    }

    fn capability_value(self: *Infer, function: graph_mod.GlobalFunctionId, node: graph_mod.GlobalNodeId, flow: *CapabilityFlow) anyerror!facts.ValueEffect {
        const saved = self.bindings;
        self.bindings = flow.bindings;
        defer {
            flow.bindings = self.bindings;
            self.bindings = saved;
        }
        return self.capability_value_inner(function, node, flow);
    }

    fn capability_value_inner(self: *Infer, function: graph_mod.GlobalFunctionId, node: graph_mod.GlobalNodeId, flow: *CapabilityFlow) anyerror!facts.ValueEffect {
        // Scalar opaque reads intentionally drop lifetime envelopes. Capability
        // origins are a separate domain and survive loading an address value.
        const targets = try self.capability_address_targets(node, flow);
        if (targets.len != 0 and self.graph.node(node).content == .binding_use) {
            var current = try self.capability_value_inner(function, targets[0], flow);
            const target_type = self.graph.node(targets[0]).ty;
            for (targets[1..]) |target|
                current = try self.joinStorageAlternatives(target_type, current, try self.capability_value_inner(function, target, flow));
            return current;
        }
        return switch (self.graph.node(node).content) {
            .value_sequence, .replacement => |block| blk: {
                const value = self.graph.blocks.items[@intFromEnum(block)].ret_val orelse break :blk .{};
                break :blk try self.capability_value_inner(function, value, flow);
            },
            .binding_use => |binding| blk: {
                if (self.bindings.get(binding)) |value| break :blk value.*;
                const value = try self.inferExpression(function, node);
                if (self.inputIndex(function, binding)) |input| if (self.graph.binding(binding).mutability == .constant)
                    break :blk try self.inputReferenceObservations(value, self.graph.binding(binding).ty, .{ .input_index = input }, 0);
                break :blk value;
            },
            .dereference => |read| blk: {
                const local = try self.capability_address_targets(read.pointer, flow);
                if (local.len != 0) {
                    var current = try self.capability_value_inner(function, local[0], flow);
                    const target_type = self.graph.node(local[0]).ty;
                    for (local[1..]) |target|
                        current = try self.joinStorageAlternatives(target_type, current, try self.capability_value_inner(function, target, flow));
                    break :blk current;
                }
                const value = try self.capability_value_inner(function, read.pointer, flow);
                if (value.reference_relation) |relation| if (relation.grade == .identity and relation.source.projections.len == 0) {
                    const projected = try self.projectValueEffect(value, .dereference);
                    var path = relation.source;
                    path.projections = &.{.dereference};
                    break :blk try self.inputReferenceObservations(projected, self.graph.node(node).ty orelse return projected, path, 0);
                };
                if (value.fields.len != 0 or value.variants.len != 0) break :blk value;
                break :blk try self.projectValueEffect(value, .dereference);
            },
            .address_of, .move_value, .denied_implicit_copy => |value| self.capability_value_inner(function, value, flow),
            .struct_field_access => |field| self.projectValueEffect(try self.capability_value_inner(function, field.value, flow), .{ .field = field.field_index }),
            .array_index => |index| self.projectArrayEffect(
                try self.capability_value_inner(function, index.array_ptr, flow),
                index.array_ptr,
                if (self.staticIndex(index.index)) |selected| .{ .static_index = selected } else .dynamic_index,
            ),
            .choice_payload_access => |access| blk: {
                const ty = self.graph.node(access.value).ty orelse break :blk .{};
                const index = self.variantIndex(ty, access.variant) orelse break :blk .{};
                break :blk try self.projectValueEffect(try self.capability_value_inner(function, access.value, flow), .{ .variant = index });
            },
            .choice_literal => |literal| try self.choiceValueEffect(
                self.variantIndex(literal.choice_type, literal.variant) orelse return .{},
                if (literal.payload) |payload| try self.capability_value_inner(function, payload, flow) else .{},
            ),
            .function_call => |call| blk: {
                var result = try self.inferExpression(function, node);
                if (call.callee_value != null) break :blk result;
                const callee = self.graph.function(call.callee);
                if (callee.safety_primitive == .none) break :blk result;
                const relation = self.primitiveReferenceRelation(callee) orelse break :blk result;
                const arguments = self.structArguments(call.input) orelse break :blk result;
                if (relation.source.input_index >= arguments.len) break :blk result;
                const argument = arguments[relation.source.input_index].value;
                // Capability queries may describe contents for a local
                // pointer alias. That is not the pointer passed to the view.
                if ((try self.capability_address_targets(argument, flow)).len != 0) break :blk result;
                const input = try self.capability_value_inner(function, argument, flow);
                if (input.reference_relation) |source| result.reference_relation = source.then(relation.grade);
                break :blk result;
            },
            .explicit_cast => |cast| self.capability_value_inner(function, cast.value, flow),
            else => self.inferExpression(function, node),
        };
    }

    fn capabilityConflictsEqual(self: *Infer, a: CapabilityConflict, b: CapabilityConflict) bool {
        return (self.capability_source_equal(a.first, b.first) and self.capability_source_equal(a.second, b.second)) or
            (self.capability_source_equal(a.first, b.second) and self.capability_source_equal(a.second, b.first));
    }

    fn record_capability_conflict(self: *Infer, flow: *CapabilityFlow, first: CapabilitySource, second: CapabilitySource) !void {
        if (self.capability_source_equal(first, second)) {
            for (flow.counts.items) |*count| if (self.capability_source_equal(count.source, first)) {
                count.maximum = 2;
                return;
            };
        }
        for (flow.conflicts.items) |pair| {
            if (self.capabilityConflictsEqual(pair, .{ .first = first, .second = second })) return;
        }
        try flow.conflicts.append(.{ .first = first, .second = second });
    }

    fn capability_sources(self: *Infer, effect: facts.ValueEffect) ![]const CapabilitySource {
        var sources = std.array_list.Managed(CapabilitySource).init(self.allocator);
        for (effect.input_dependencies) |dependency| if (!dependency.validity_only) {
            try sources.append(.{ .input = dependency.path });
        };
        for (effect.input_storage_capabilities) |path| try sources.append(.{ .input = path });
        for (effect.input_place_values) |path| try sources.append(.{ .input = path });
        for (effect.fresh_storage_capabilities) |source| try sources.append(.{ .fresh = source });
        var unique = std.array_list.Managed(CapabilitySource).init(self.allocator);
        for (sources.items) |source| {
            var found = false;
            for (unique.items) |previous| if (self.capability_source_equal(source, previous)) {
                found = true;
                break;
            };
            if (!found) try unique.append(source);
        }
        return unique.toOwnedSlice();
    }

    fn apply_capability_flow(self: *Infer, flow: *CapabilityFlow, incoming: *const CapabilityFlow) !void {
        // Preserve alternatives: two paths consumed on disjoint branches must
        // remain a single use even when callers pass aliases for those paths.
        for (incoming.counts.items) |count| for (flow.counts.items) |previous| {
            if (previous.maximum != 0 and count.maximum != 0) try self.record_capability_conflict(flow, previous.source, count.source);
        };
        for (incoming.counts.items) |count| {
            try self.add_capability_count(flow, count.source, count.minimum, count.maximum);
            if (count.requires_authorization) try self.require_capability_source(flow, count.source);
        }
        for (incoming.conflicts.items) |pair| try self.record_capability_conflict(flow, pair.first, pair.second);
    }

    fn consume_capability_effect(self: *Infer, flow: *CapabilityFlow, effect: facts.ValueEffect, minimum: u2, maximum: u2) !void {
        const sources = try self.capability_sources(effect);
        var incoming = CapabilityFlow.init(self.allocator);
        defer incoming.deinit();
        for (sources) |source| try self.add_capability_count(&incoming, source, if (sources.len > 1) 0 else minimum, maximum);
        try self.apply_capability_flow(flow, &incoming);
    }

    fn infer_capability_block(self: *Infer, function: graph_mod.GlobalFunctionId, block: graph_mod.GlobalBlockId, flow: *CapabilityFlow, exits: *?CapabilityFlow) anyerror!void {
        const record = self.graph.blocks.items[@intFromEnum(block)];
        for (self.graph.node_refs.items[record.nodes.start..][0..record.nodes.len]) |node| {
            if (!flow.reachable) break;
            try self.infer_capability_node(function, node, flow, exits);
        }
        if (flow.reachable) if (record.ret_val) |value| {
            const nodes = self.graph.node_refs.items[record.nodes.start..][0..record.nodes.len];
            if (std.mem.indexOfScalar(graph_mod.GlobalNodeId, nodes, value) == null) try self.infer_capability_node(function, value, flow, exits);
        };
    }

    fn join_capability_alternative(self: *Infer, flow: *const CapabilityFlow, exits: *?CapabilityFlow) !void {
        if (exits.*) |*previous| try self.join_capability_flows(previous, previous, flow) else exits.* = try flow.clone(self.allocator);
    }

    fn infer_capability_call(self: *Infer, function: graph_mod.GlobalFunctionId, callee: graph_mod.GlobalFunctionId, arguments: []const graph_mod.ValueField, flow: *CapabilityFlow) !void {
        const primitive = self.graph.function(callee).safety_primitive;
        if (primitive_transfer.forPrimitive(primitive).requires_storage_input) |index| {
            if (index < arguments.len) {
                const sources = try self.capability_sources(try self.capability_value(function, arguments[index].value, flow));
                for (sources) |source| try self.require_capability_source(flow, source);
            }
        }
        if (primitive_transfer.forPrimitive(primitive).consumes_storage_input) |index| {
            if (index < arguments.len) try self.consume_capability_effect(flow, try self.capability_value(function, arguments[index].value, flow), 1, 1);
            return;
        }
        const summary = self.engine.summaryFor(callee) orelse return;
        try self.substitute_capability_uses(function, summary, arguments, flow);
    }

    fn mapped_capability_value(self: *Infer, function: graph_mod.GlobalFunctionId, target: facts.InputPath, arguments: []const graph_mod.ValueField, flow: *CapabilityFlow) !facts.ValueEffect {
        if (target.input_index >= arguments.len) return .{};
        var value = try self.capability_value(function, arguments[target.input_index].value, flow);
        for (target.projections) |projection| value = try self.projectValueEffect(value, projection);
        return value;
    }

    fn substitute_capability_uses(self: *Infer, function: graph_mod.GlobalFunctionId, summary: facts.SafetySummary, arguments: []const graph_mod.ValueField, flow: *CapabilityFlow) !void {
        var incoming = CapabilityFlow.init(self.allocator);
        defer incoming.deinit();
        for (summary.storage_capability_uses) |use| {
            const sources = try self.capability_sources(try self.mapped_capability_value(function, use.target, arguments, flow));
            for (sources) |source| {
                if (use.requires_authorization) try self.require_capability_source(&incoming, source);
                var found = false;
                for (incoming.counts.items) |*count| if (self.capability_source_equal(count.source, source)) {
                    count.minimum = @max(count.minimum, if (sources.len > 1) @as(u2, 0) else use.minimum);
                    count.maximum = @max(count.maximum, use.maximum);
                    found = true;
                    break;
                };
                if (!found) try self.add_capability_count(&incoming, source, if (sources.len > 1) 0 else use.minimum, use.maximum);
            }
        }
        for (summary.storage_capability_conflicts) |pair| {
            const first = try self.capability_sources(try self.mapped_capability_value(function, pair.first, arguments, flow));
            const second = try self.capability_sources(try self.mapped_capability_value(function, pair.second, arguments, flow));
            for (first) |left| for (second) |right| {
                try self.record_capability_conflict(&incoming, left, right);
            };
        }
        try self.apply_capability_flow(flow, &incoming);
    }

    fn inferLoopCapabilities(
        self: *Infer,
        function: graph_mod.GlobalFunctionId,
        loop: @import("finite_dataflow.zig").SemanticLoop,
        flow: *CapabilityFlow,
        exits: *?CapabilityFlow,
    ) anyerror!void {
        if (!flow.reachable) return;
        const control = loop.control;
        const before_condition = flow.calls.count();
        try self.infer_capability_node(function, control.condition, flow, exits);
        if (!flow.reachable or loop.bodyIsUnreachable(self.graph)) return;

        const previous_loop = self.loop_capability_effects;
        defer self.loop_capability_effects = previous_loop;
        var header = try flow.clone(self.allocator);
        defer header.deinit();
        var broken: ?CapabilityFlow = null;
        defer if (broken) |*exit| exit.deinit();
        const budget = 64 +| header.bindings.count();
        var can_repeat = false;
        for (0..budget) |_| {
            try self.cancellation.check();
            var transfers: LoopTransfersFor(CapabilityFlow) = .{};
            defer transfers.deinit();
            self.loop_capability_effects = &transfers;
            defer self.loop_capability_effects = previous_loop;

            var backedge = try header.clone(self.allocator);
            defer backedge.deinit();
            // Calls evaluated before the loop stay cached. Calls from a
            // previous iteration do not suppress a fresh body or condition.
            backedge.calls.clearRetainingCapacity();
            for (flow.calls.keys()) |call| try backedge.calls.put(self.allocator, call, {});
            try self.infer_capability_block(function, loop.body, &backedge, exits);
            if (transfers.break_flow) |*exit| try self.join_capability_alternative(exit, &broken);
            if (transfers.continue_flow) |*continued|
                try self.join_capability_fallthrough(&backedge, &backedge, continued);
            for (control.steps(.backedge)) |step| {
                if (!backedge.reachable) break;
                switch (step) {
                    .none => {},
                    .increment => |node| try self.infer_capability_node(function, node, &backedge, exits),
                    .condition => |node| {
                        for (flow.calls.keys()[before_condition..]) |call| _ = backedge.calls.swapRemove(call);
                        try self.infer_capability_node(function, node, &backedge, exits);
                    },
                }
            }
            if (!backedge.reachable) break;
            can_repeat = true;

            var next = CapabilityFlow.init(self.allocator);
            defer next.deinit();
            // The header includes entry and every previously reached
            // alternative. Keep that evidence when propagating a new turn.
            try self.join_capability_flows(&next, &header, &backedge);
            if (self.capabilityLoopStateEqual(&header, &next)) break;
            std.mem.swap(CapabilityFlow, &header, &next);
        } else return error.CapabilityLoopDidNotConverge;

        if (loop.literalCondition(self.graph) orelse false) {
            // Repeating paths can exercise authority even if they never
            // return. Preserve their effects separately from fallthrough.
            if (can_repeat) try self.join_capability_alternative(&header, exits);
            if (broken) |*exit| {
                std.mem.swap(CapabilityFlow, flow, exit);
            } else {
                flow.reachable = false;
            }
            return;
        }
        if (broken) |*exit| try self.join_capability_flows(&header, &header, exit);
        std.mem.swap(CapabilityFlow, flow, &header);
    }

    fn capabilityLoopStateEqual(self: *Infer, left: *const CapabilityFlow, right: *const CapabilityFlow) bool {
        if (left.reachable != right.reachable or left.calls.count() != right.calls.count() or
            left.counts.items.len != right.counts.items.len or left.conflicts.items.len != right.conflicts.items.len or
            left.bindings.count() != right.bindings.count() or left.addresses.count() != right.addresses.count()) return false;
        for (left.calls.keys()) |call| if (!right.calls.contains(call)) return false;
        for (left.counts.items, 0..) |a, index| {
            const b = if (self.capability_source_equal(a.source, right.counts.items[index].source))
                right.counts.items[index]
            else for (right.counts.items) |candidate| {
                if (self.capability_source_equal(a.source, candidate.source)) break candidate;
            } else return false;
            if (a.minimum != b.minimum or a.maximum != b.maximum or
                a.requires_authorization != b.requires_authorization) return false;
        }
        for (left.conflicts.items, 0..) |a, index| {
            if (self.capabilityConflictsEqual(a, right.conflicts.items[index])) continue;
            for (right.conflicts.items) |candidate| {
                if (self.capabilityConflictsEqual(a, candidate)) break;
            } else return false;
        }
        var bindings = left.bindings.iterator();
        while (bindings.next()) |entry| {
            const other = right.bindings.get(entry.key_ptr.*) orelse return false;
            if (entry.value_ptr.* != other and !summaries.valueEffectEql(entry.value_ptr.*.*, other.*)) return false;
        }
        var addresses = left.addresses.iterator();
        while (addresses.next()) |entry| {
            const other = right.addresses.get(entry.key_ptr.*) orelse return false;
            if (std.mem.eql(graph_mod.GlobalNodeId, entry.value_ptr.*, other)) continue;
            if (entry.value_ptr.len != other.len) return false;
            for (entry.value_ptr.*) |target| {
                if (std.mem.indexOfScalar(graph_mod.GlobalNodeId, other, target) == null) return false;
            }
        }
        return true;
    }

    fn infer_capability_node(self: *Infer, function: graph_mod.GlobalFunctionId, node: graph_mod.GlobalNodeId, flow: *CapabilityFlow, exits: *?CapabilityFlow) anyerror!void {
        const content = self.graph.node(node).content;
        if (content == .function_call or content == .virtual_call) {
            // Block result expressions can reference an already evaluated call
            // node. Codegen caches that value; do not consume it a second time.
            if (flow.calls.contains(node)) return;
            try flow.calls.put(self.allocator, node, {});
        }
        switch (self.graph.node(node).content) {
            .binding_declaration => |binding| {
                const record = self.graph.binding(binding);
                if (!record.deferred_initialization) if (record.initialization) |value| {
                    try self.infer_capability_node(function, value, flow, exits);
                    try flow.bindings.put(binding, try self.bindingEffect(try self.capability_value(function, value, flow)));
                    try flow.addresses.put(binding, try self.capability_address_targets(value, flow));
                };
            },
            .assignment => |assignment| {
                try self.infer_capability_node(function, assignment.value, flow, exits);
                try flow.bindings.put(assignment.binding, try self.bindingEffect(try self.capability_value(function, assignment.value, flow)));
                try flow.addresses.put(assignment.binding, try self.capability_address_targets(assignment.value, flow));
            },
            .function_call => |call| {
                if (call.callee_value) |value| try self.infer_capability_node(function, value, flow, exits);
                try self.infer_capability_node(function, call.input, flow, exits);
                if (self.structArguments(call.input)) |arguments| try self.infer_capability_call(function, call.callee, arguments, flow);
            },
            .virtual_call => |id| {
                const call = self.graph.virtual_calls.items[@intFromEnum(id)];
                try self.infer_capability_node(function, call.input, flow, exits);
                const summary = try self.virtualSummary(call.safety_methods) orelse return;
                if (self.structArguments(call.input)) |arguments| try self.substitute_capability_uses(function, summary, arguments, flow);
            },

            .if_statement => |branch| {
                try self.infer_capability_node(function, branch.condition, flow, exits);
                if (@import("finite_dataflow.zig").constantCondition(self.graph, branch.condition)) |take| {
                    if (if (take) branch.then_block else branch.else_block) |child|
                        try self.infer_capability_block(function, child, flow, exits);
                    return;
                }
                var left = try flow.clone(self.allocator);
                defer left.deinit();
                var right = try flow.clone(self.allocator);
                defer right.deinit();
                try self.infer_capability_block(function, branch.then_block, &left, exits);
                if (branch.else_block) |block| try self.infer_capability_block(function, block, &right, exits);
                try self.join_capability_fallthrough(flow, &left, &right);
            },
            .while_statement, .for_statement => {
                const loop = @import("finite_dataflow.zig").SemanticLoop.fromNode(self.graph.node(node));
                if (loop.initializer) |value| try self.infer_capability_node(function, value, flow, exits);
                try self.inferLoopCapabilities(function, loop, flow, exits);
            },
            .choice_literal => |literal| {
                if (literal.payload) |value| try self.infer_capability_node(function, value, flow, exits);
            },
            .switch_statement => |id| {
                const statement = self.graph.switches.items[@intFromEnum(id)];
                try self.infer_capability_node(function, statement.expression, flow, exits);
                const choice = try self.capability_value(function, statement.expression, flow);
                var joined: ?CapabilityFlow = null;
                defer if (joined) |*value| value.deinit();
                for (self.graph.switch_cases.items[statement.cases.start..][0..statement.cases.len]) |case| {
                    var branch = try flow.clone(self.allocator);
                    defer branch.deinit();
                    if (case.payload_binding) |binding| {
                        if (self.graph.node(statement.expression).ty) |ty| if (self.variantIndex(ty, case.variant)) |index| {
                            try branch.bindings.put(binding, try self.bindingEffect(try self.projectValueEffect(choice, .{ .variant = index })));
                        };
                    }
                    try self.infer_capability_block(function, case.body, &branch, exits);
                    if (joined) |*value| try self.join_capability_fallthrough(value, value, &branch) else joined = try branch.clone(self.allocator);
                }
                if (statement.default_block) |block| {
                    var branch = try flow.clone(self.allocator);
                    defer branch.deinit();
                    try self.infer_capability_block(function, block, &branch, exits);
                    if (joined) |*value| try self.join_capability_fallthrough(value, value, &branch) else joined = try branch.clone(self.allocator);
                } else if (!statement.exhaustive) {
                    if (joined) |*value| try self.join_capability_fallthrough(value, value, flow) else joined = try flow.clone(self.allocator);
                }
                if (joined) |*value| {
                    std.mem.swap(CapabilityFlow, flow, value);
                }
            },
            .logical_operation => |op| {
                try self.infer_capability_node(function, op.left, flow, exits);
                var right = try flow.clone(self.allocator);
                defer right.deinit();
                try self.infer_capability_node(function, op.right, &right, exits);
                try self.join_capability_flows(flow, flow, &right);
            },
            .nullable_unwrap_or => |id| {
                const unwrap = self.graph.nullable_unwraps.items[@intFromEnum(id)];
                try self.infer_capability_node(function, unwrap.nullable_value, flow, exits);
                var fallback = try flow.clone(self.allocator);
                defer fallback.deinit();
                try self.infer_capability_node(function, unwrap.fallback_value, &fallback, exits);
                try self.join_capability_flows(flow, flow, &fallback);
            },
            .pointer_assignment => |assignment| {
                try self.infer_capability_node(function, assignment.pointer, flow, exits);
                // The destination is evaluated before the RHS can retarget
                // the reference used to select it.
                const targets = try self.capability_address_targets(assignment.pointer, flow);
                try self.infer_capability_node(function, assignment.value, flow, exits);
                const value = try self.capability_value(function, assignment.value, flow);
                if (targets.len != 0) for (targets) |target| {
                    const replacement = if (targets.len == 1) value else try self.joinStorageAlternatives(
                        self.graph.node(assignment.value).ty,
                        try self.capability_value(function, target, flow),
                        value,
                    );
                    try self.store_capability_target(function, target, replacement, flow);
                } else try self.store_capability_target(function, assignment.pointer, value, flow);
            },
            .struct_field_store => |store| {
                try self.infer_capability_node(function, store.struct_ptr, flow, exits);
                const targets = try self.capability_address_targets(store.struct_ptr, flow);
                try self.infer_capability_node(function, store.value, flow, exits);
                const value = try self.capability_value(function, store.value, flow);
                if (targets.len != 0) for (targets) |target| {
                    const replacement = if (targets.len == 1) value else try self.joinStorageAlternatives(
                        store.field_type,
                        try self.projectValueEffect(try self.capability_value(function, target, flow), .{ .field = store.field_index }),
                        value,
                    );
                    try self.storeCapabilityProjection(function, target, .{ .field = store.field_index }, replacement, flow);
                } else try self.storeCapabilityProjection(function, store.struct_ptr, .{ .field = store.field_index }, value, flow);
            },
            .array_store => |store| {
                try self.infer_capability_node(function, store.array_ptr, flow, exits);
                const base = self.graph.node(store.array_ptr);
                const targets = if (base.ty != null and types.arrayElement(self.graph, base.ty.?) != null)
                    &[_]graph_mod.GlobalNodeId{store.array_ptr}
                else
                    try self.capability_address_targets(store.array_ptr, flow);
                try self.infer_capability_node(function, store.index, flow, exits);
                try self.infer_capability_node(function, store.value, flow, exits);
                const index = self.staticIndex(store.index) orelse return;
                if (targets.len == 0) return;
                const projection: facts.Projection = .{ .static_index = index };
                const value = try self.capability_value(function, store.value, flow);
                for (targets) |target| {
                    const replacement = if (targets.len == 1) value else try self.joinStorageAlternatives(
                        self.graph.node(store.value).ty,
                        try self.projectValueEffect(try self.capability_value(function, target, flow), projection),
                        value,
                    );
                    try self.storeCapabilityProjection(function, target, projection, replacement, flow);
                }
            },
            .array_index => |index| {
                try self.infer_capability_node(function, index.array_ptr, flow, exits);
                try self.infer_capability_node(function, index.index, flow, exits);
            },
            .error_propagation => |id| {
                const propagation = self.graph.error_propagations.items[@intFromEnum(id)];
                try self.infer_capability_node(function, propagation.errable_value, flow, exits);
                var failed = try flow.clone(self.allocator);
                defer failed.deinit();
                for (self.graph.node_refs.items[propagation.cleanup_nodes.start..][0..propagation.cleanup_nodes.len]) |value| try self.infer_capability_node(function, value, &failed, exits);
                try self.join_capability_alternative(&failed, exits);
            },
            .auto_deinit_binding => |id| {
                if (self.cleanup) |active| if (!active.roots.contains(id)) return;
                const cleanup = self.graph.auto_deinits.items[@intFromEnum(id)];
                try self.infer_cleanup_operation_capabilities(function, cleanup.deinit_fn, cleanup.input, cleanup.fields, flow, exits);
            },
            .return_statement => |ret| {
                if (ret.expression) |value| try self.infer_capability_node(function, value, flow, exits);
                for (self.graph.node_refs.items[ret.cleanup.start..][0..ret.cleanup.len]) |value| try self.infer_capability_node(function, value, flow, exits);
                try self.join_capability_alternative(flow, exits);
                flow.reachable = false;
            },
            .break_statement, .continue_statement => {
                if (self.loop_capability_effects) |transfers| {
                    const destination = if (content == .break_statement) &transfers.break_flow else &transfers.continue_flow;
                    try self.join_capability_alternative(flow, destination);
                }
                flow.reachable = false;
            },
            .abort_statement => {
                try self.join_capability_alternative(flow, exits);
                flow.reachable = false;
            },
            .code_block, .value_sequence, .replacement => |block| try self.infer_capability_block(function, block, flow, exits),
            .move_value, .denied_implicit_copy, .address_of => |value| try self.infer_capability_node(function, value, flow, exits),
            .dereference => |read| try self.infer_capability_node(function, read.pointer, flow, exits),
            .struct_field_access => |field| try self.infer_capability_node(function, field.value, flow, exits),
            .choice_payload_access => |payload| try self.infer_capability_node(function, payload.value, flow, exits),
            .explicit_cast => |cast| try self.infer_capability_node(function, cast.value, flow, exits),
            .struct_value_literal => |literal| for (self.graph.value_fields.items[literal.fields.start..][0..literal.fields.len]) |field| {
                try self.infer_capability_node(function, field.value, flow, exits);
            },
            .array_literal => |literal| for (self.graph.node_refs.items[literal.elements.start..][0..literal.elements.len]) |value| {
                try self.infer_capability_node(function, value, flow, exits);
            },
            .list_literal => |literal| for (self.graph.node_refs.items[literal.elements.start..][0..literal.elements.len]) |value| {
                try self.infer_capability_node(function, value, flow, exits);
            },
            .binary_operation => |op| {
                try self.infer_capability_node(function, op.left, flow, exits);
                try self.infer_capability_node(function, op.right, flow, exits);
            },
            .comparison => |op| {
                try self.infer_capability_node(function, op.left, flow, exits);
                try self.infer_capability_node(function, op.right, flow, exits);
            },
            else => {},
        }
    }

    fn mark_unavailable_fresh_storage(self: *Infer, effect: facts.ValueEffect, counts: []const CapabilityCount) anyerror!facts.ValueEffect {
        // Input-capability consumption cannot change availability of fresh
        // storage. Preserve the immutable tree when this pass has no updates.
        const consumes_fresh = for (counts) |count| {
            if (count.source == .fresh and count.maximum != 0) break true;
        } else false;
        if (!consumes_fresh) return effect;
        var result = effect;
        var unavailable = std.array_list.Managed(facts.FreshStorageCapabilityState).init(self.allocator);
        try unavailable.appendSlice(effect.unavailable_fresh_storage);
        for (effect.fresh_storage_capabilities) |source| for (counts) |count| {
            if (count.source != .fresh or count.source.fresh != source or count.maximum == 0) continue;
            var found = false;
            for (unavailable.items) |*entry| if (entry.source == source) {
                entry.maybe_consumed = entry.maybe_consumed or count.minimum == 0;
                found = true;
                break;
            };
            if (!found) try unavailable.append(.{ .source = source, .maybe_consumed = count.minimum == 0 });
        };
        result.unavailable_fresh_storage = try unavailable.toOwnedSlice();
        if (effect.fields.len != 0) {
            const fields = try self.allocator.alloc(facts.OutputFieldEffect, effect.fields.len);
            for (effect.fields, 0..) |field, index| {
                const value = try self.allocator.create(facts.ValueEffect);
                value.* = try self.mark_unavailable_fresh_storage(field.value.*, counts);
                fields[index] = .{ .index = field.index, .value = value };
            }
            result.fields = fields;
        }
        if (effect.variants.len != 0) {
            const variants = try self.allocator.alloc(facts.OutputVariantEffect, effect.variants.len);
            for (effect.variants, 0..) |variant, index| {
                const value = try self.allocator.create(facts.ValueEffect);
                value.* = try self.mark_unavailable_fresh_storage(variant.value.*, counts);
                variants[index] = .{ .index = variant.index, .value = value };
            }
            result.variants = variants;
        }
        return result;
    }

    fn infer_cleanup_capabilities(self: *Infer, function: graph_mod.GlobalFunctionId, fields: primitives.Range(graph_mod.GlobalAutoDeinitFieldId), flow: *CapabilityFlow, exits: *?CapabilityFlow) anyerror!void {
        const children = self.graph.auto_deinit_fields.items[fields.start..][0..fields.len];
        if (children.len != 0 and children[0].is_variant) {
            var joined = try flow.clone(self.allocator);
            defer joined.deinit();
            for (children, 0..) |field, index| {
                if (self.cleanup) |active| if (!active.fields.contains(@enumFromInt(fields.start + @as(u32, @intCast(index))))) continue;
                var branch = try flow.clone(self.allocator);
                defer branch.deinit();
                try self.infer_cleanup_capability_field(function, field, &branch, exits);
                // Payload alternatives are mutually exclusive. Taking the
                // maximum use count must not add their consumptions together.
                try self.join_capability_flows(&joined, &joined, &branch);
            }
            std.mem.swap(CapabilityFlow, flow, &joined);
            return;
        }
        for (children, 0..) |field, index| {
            if (self.cleanup) |active| if (!active.fields.contains(@enumFromInt(fields.start + @as(u32, @intCast(index))))) continue;
            try self.infer_cleanup_capability_field(function, field, flow, exits);
        }
    }

    fn infer_cleanup_capability_field(self: *Infer, function: graph_mod.GlobalFunctionId, field: graph_mod.AutoDeinitField, flow: *CapabilityFlow, exits: *?CapabilityFlow) anyerror!void {
        // Capability counts saturate at repeated use. Two applications retain
        // the single-use obligation without expanding a fixed array dimension.
        const repetitions = @min(field.repeat_count orelse 1, 2);
        for (0..repetitions) |_| try self.infer_cleanup_operation_capabilities(function, field.deinit_fn, field.input, field.fields, flow, exits);
    }

    fn infer_cleanup_operation_capabilities(self: *Infer, function: graph_mod.GlobalFunctionId, callee: ?graph_mod.GlobalFunctionId, input: ?graph_mod.GlobalNodeId, fields: primitives.Range(graph_mod.GlobalAutoDeinitFieldId), flow: *CapabilityFlow, exits: *?CapabilityFlow) anyerror!void {
        const alternative = callee != null and fields.len != 0;
        var whole = if (alternative) try flow.clone(self.allocator) else CapabilityFlow.init(self.allocator);
        defer whole.deinit();
        const selected = if (alternative) &whole else flow;
        if (input) |node| {
            try self.infer_capability_node(function, node, selected, exits);
            if (callee) |id| if (self.structArguments(node)) |arguments| try self.infer_capability_call(function, id, arguments, selected);
        }
        try self.infer_cleanup_capabilities(function, fields, flow, exits);
        if (alternative) try self.join_capability_fallthrough(flow, &whole, flow);
    }

    const SymbolicInputOverride = struct {
        input_index: u32,
        effect: facts.ValueEffect,
    };

    // Each inference run observes one output selector. Three classes suffice;
    // independent outputs never form a Cartesian product of branch states.
    const OutcomeClass = enum { unknown, selected, other };

    const InputPostStateFlow = struct {
        states: std.array_list.Managed(facts.PlacePostState),
        reachable: bool = true,
        outcome: OutcomeClass = .unknown,
        domains: std.array_list.Managed(facts.InputDomain),
        // Leaves have no alternatives. The parent retains a conservative union
        // for loop widening; sequential statements visit each leaf separately.
        alternatives: std.array_list.Managed(InputPostStateFlow),

        fn init(allocator: std.mem.Allocator) InputPostStateFlow {
            return .{ .states = .init(allocator), .domains = .init(allocator), .alternatives = .init(allocator) };
        }

        fn deinit(self: *InputPostStateFlow) void {
            self.states.deinit();
            self.domains.deinit();
            for (self.alternatives.items) |*branch| branch.deinit();
            self.alternatives.deinit();
        }

        fn clone(self: *const InputPostStateFlow, allocator: std.mem.Allocator) !InputPostStateFlow {
            var result = InputPostStateFlow.init(allocator);
            errdefer result.deinit();
            try result.states.appendSlice(self.states.items);
            try result.domains.appendSlice(self.domains.items);
            result.reachable = self.reachable;
            result.outcome = self.outcome;
            for (self.alternatives.items) |*branch| {
                var retained = try branch.clone(allocator);
                result.alternatives.append(retained) catch |err| {
                    retained.deinit();
                    return err;
                };
            }
            return result;
        }

        fn collapse(self: *InputPostStateFlow) void {
            for (self.alternatives.items) |*branch| branch.deinit();
            self.alternatives.clearRetainingCapacity();
        }
    };

    fn LoopTransfersFor(comptime Flow: type) type {
        return struct {
            break_flow: ?Flow = null,
            continue_flow: ?Flow = null,

            fn deinit(self: *@This()) void {
                if (self.break_flow) |*flow| flow.deinit();
                if (self.continue_flow) |*flow| flow.deinit();
            }
        };
    }

    const OpaqueEmptyState = struct {
        emptied: std.array_list.Managed(facts.InputPath),
        reachable: bool = true,
        outcome_variant: ?u32 = null,
        outcome_parent_mismatch: bool = false,

        fn init(allocator: std.mem.Allocator) OpaqueEmptyState {
            return .{ .emptied = std.array_list.Managed(facts.InputPath).init(allocator) };
        }

        fn deinit(self: *OpaqueEmptyState) void {
            self.emptied.deinit();
        }

        fn clone(self: *const OpaqueEmptyState, allocator: std.mem.Allocator) !OpaqueEmptyState {
            var result = OpaqueEmptyState.init(allocator);
            errdefer result.deinit();
            try result.emptied.appendSlice(self.emptied.items);
            result.reachable = self.reachable;
            result.outcome_variant = self.outcome_variant;
            result.outcome_parent_mismatch = self.outcome_parent_mismatch;
            return result;
        }
    };

    fn inferInputPostStates(
        self: *Infer,
        function_id: graph_mod.GlobalFunctionId,
        block_id: graph_mod.GlobalBlockId,
        flow: *InputPostStateFlow,
        exits: *?std.array_list.Managed(facts.PlacePostState),
    ) anyerror!void {
        const previous_sink = self.post_domain_sink;
        self.post_domain_sink = &flow.domains;
        defer self.post_domain_sink = previous_sink;
        const block = self.graph.blocks.items[@intFromEnum(block_id)];
        for (self.graph.node_refs.items[block.nodes.start..][0..block.nodes.len]) |node_id| {
            if (!flow.reachable) break;
            try self.inferInputPostStatesNode(function_id, node_id, flow, exits);
        }
        if (flow.reachable) if (block.ret_val) |value| {
            const nodes = self.graph.node_refs.items[block.nodes.start..][0..block.nodes.len];
            if (std.mem.indexOfScalar(graph_mod.GlobalNodeId, nodes, value) == null)
                try self.inferInputPostStatesNode(function_id, value, flow, exits);
        };
    }

    fn classifyOutcome(self: *const Infer, variant: ?u32, mismatch: bool) OutcomeClass {
        const selected = self.selected_outcome orelse return .unknown;
        if (mismatch) return .other;
        return if (variant) |tag| if (tag == selected.variant_index) .selected else .other else .unknown;
    }

    fn inferInputPostStatesNode(self: *Infer, function: graph_mod.GlobalFunctionId, node: graph_mod.GlobalNodeId, flow: *InputPostStateFlow, exits: *?std.array_list.Managed(facts.PlacePostState)) anyerror!void {
        if (!flow.reachable) return;
        if (flow.alternatives.items.len == 0) {
            const previous_sink = self.post_domain_sink;
            self.post_domain_sink = &flow.domains;
            defer self.post_domain_sink = previous_sink;
            return self.inferInputPostStatesLeaf(function, node, flow, exits);
        }
        var joined = InputPostStateFlow.init(self.allocator);
        defer joined.deinit();
        joined.reachable = false;
        for (flow.alternatives.items) |*alternative| {
            var branch = try alternative.clone(self.allocator);
            defer branch.deinit();
            try self.inferInputPostStatesNode(function, node, &branch, exits);
            try self.joinInputPostStateFallthrough(&joined, &joined, &branch);
        }
        std.mem.swap(InputPostStateFlow, flow, &joined);
    }

    fn inferInputPostStatesLeaf(
        self: *Infer,
        function_id: graph_mod.GlobalFunctionId,
        node_id: graph_mod.GlobalNodeId,
        flow: *InputPostStateFlow,
        exits: *?std.array_list.Managed(facts.PlacePostState),
    ) anyerror!void {
        const node = self.graph.node(node_id);
        const states = &flow.states;
        switch (node.content) {
            .binding_declaration => |binding| {
                const record = self.graph.binding(binding);
                if (!record.deferred_initialization) if (record.initialization) |initialization|
                    try self.inferInputPostStatesExpression(function_id, initialization, states, exits);
            },
            .assignment => |assignment| {
                if (try self.inferOutputCallAssignment(function_id, assignment.binding, assignment.value, flow, exits)) return;
                const previous_forwarded = self.forwarded_outcome;
                const previous_leaf = self.forwarded_leaf_selected;
                defer self.forwarded_outcome = previous_forwarded;
                defer self.forwarded_leaf_selected = previous_leaf;
                self.forwarded_outcome = null;
                self.forwarded_leaf_selected = false;
                try self.inferInputPostStatesExpression(function_id, assignment.value, states, exits);
                if (self.selected_outcome) |selected| if (self.outputIndex(function_id, assignment.binding)) |index| {
                    if (index == selected.output_index) {
                        const known = try self.knownOutcome(try self.inferExpression(function_id, assignment.value), selected.parent_variants);
                        const origin = try self.expressionForwardOrigin(assignment.value);
                        const selected_origin = if (self.selected_forward) |forwarded| if (origin) |actual| actual.call == forwarded.call and actual.output_index == forwarded.selector.output_index else false else false;
                        flow.outcome = if (selected_origin and self.selected_forward_applied and !known.mismatch) .selected else self.classifyOutcome(known.variant, known.mismatch);
                    }
                };
            },
            .function_call, .virtual_call => try self.inferInputPostStatesExpression(function_id, node_id, states, exits),
            .pointer_assignment => |assignment| {
                try self.inferInputPostStatesExpression(function_id, assignment.pointer, states, exits);
                const targets = try self.inferWriteTargets(function_id, node_id, states.items);
                try self.inferInputPostStatesExpression(function_id, assignment.value, states, exits);
                const reference_targets = try self.referenceValueTargets(function_id, assignment.value, states.items);
                try self.recordInputPostState(
                    states,
                    targets,
                    .{ .initialized = true },
                    try self.inferExpression(function_id, assignment.value),
                    false,
                    false,
                    false,
                    true,
                    .definite,
                );
                self.setReferenceTargets(states, targets, reference_targets, false);
                try self.refreshCapturedReferenceSlots(function_id, node_id, states);
            },
            .struct_field_store => |store| {
                try self.inferInputPostStatesExpression(function_id, store.struct_ptr, states, exits);
                const targets = try self.inferWriteTargets(function_id, node_id, states.items);
                try self.inferInputPostStatesExpression(function_id, store.value, states, exits);
                const reference_targets = try self.referenceValueTargets(function_id, store.value, states.items);
                try self.recordInputPostState(
                    states,
                    targets,
                    .{ .initialized = true },
                    try self.inferExpression(function_id, store.value),
                    false,
                    false,
                    false,
                    true,
                    .definite,
                );
                self.setReferenceTargets(states, targets, reference_targets, false);
                try self.refreshCapturedReferenceSlots(function_id, node_id, states);
            },
            .array_store => |store| {
                try self.inferInputPostStatesExpression(function_id, store.array_ptr, states, exits);
                try self.inferInputPostStatesExpression(function_id, store.index, states, exits);
                const targets = try self.inferWriteTargets(function_id, node_id, states.items);
                try self.inferInputPostStatesExpression(function_id, store.value, states, exits);
                const reference_targets = try self.referenceValueTargets(function_id, store.value, states.items);
                try self.recordInputPostState(
                    states,
                    targets,
                    .{ .initialized = true },
                    try self.inferExpression(function_id, store.value),
                    false,
                    false,
                    false,
                    true,
                    .definite,
                );
                self.setReferenceTargets(states, targets, reference_targets, false);
                try self.refreshCapturedReferenceSlots(function_id, node_id, states);
            },
            .if_statement => |statement| {
                try self.inferInputPostStatesExpression(function_id, statement.condition, states, exits);
                if (@import("finite_dataflow.zig").constantCondition(self.graph, statement.condition)) |take| {
                    if (if (take) statement.then_block else statement.else_block) |child|
                        try self.inferInputPostStates(function_id, child, flow, exits);
                    return;
                }
                var then_flow = try flow.clone(self.allocator);
                defer then_flow.deinit();
                try self.inferInputPostStates(function_id, statement.then_block, &then_flow, exits);
                var else_flow = try flow.clone(self.allocator);
                defer else_flow.deinit();
                if (statement.else_block) |child|
                    try self.inferInputPostStates(function_id, child, &else_flow, exits);
                try self.joinInputPostStateFallthrough(flow, &then_flow, &else_flow);
            },
            .while_statement, .for_statement => {
                const loop = @import("finite_dataflow.zig").SemanticLoop.fromNode(node);
                if (loop.initializer) |initialization|
                    try self.inferInputPostStatesNode(function_id, initialization, flow, exits);
                if (!flow.reachable) return;
                if (node.content == .for_statement) flow.collapse();
                try self.inferLoopPostStates(function_id, loop, flow, exits);
            },
            .switch_statement => |switch_id| {
                const statement = self.graph.switches.items[@intFromEnum(switch_id)];
                try self.inferInputPostStatesExpression(function_id, statement.expression, states, exits);
                var joined: ?InputPostStateFlow = null;
                defer if (joined) |*joined_flow| joined_flow.deinit();

                for (self.graph.switch_cases.items[statement.cases.start..][0..statement.cases.len]) |case| {
                    var branch = try flow.clone(self.allocator);
                    defer branch.deinit();
                    try self.inferInputPostStates(function_id, case.body, &branch, exits);
                    try self.joinInputPostStateFlowBranch(&joined, &branch);
                }
                if (statement.default_block) |child| {
                    var branch = try flow.clone(self.allocator);
                    defer branch.deinit();
                    try self.inferInputPostStates(function_id, child, &branch, exits);
                    try self.joinInputPostStateFlowBranch(&joined, &branch);
                } else if (!statement.exhaustive) {
                    try self.joinInputPostStateFlowBranch(&joined, flow);
                }
                if (joined) |*joined_flow|
                    try self.copyInputPostStateFlow(flow, joined_flow)
                else
                    flow.reachable = false;
            },
            .return_statement => |statement| {
                if (statement.expression) |expression|
                    try self.inferInputPostStatesExpression(function_id, expression, states, exits);
                try self.inferInputPostStatesRange(function_id, statement.cleanup, flow, exits);
                if (flow.reachable) try self.recordOutcomeExit(exits, flow);
                flow.reachable = false;
            },
            .replacement => |child| {
                const plan = try @import("../global/replacement.zig").plan(self.graph, node_id);
                const targets = try self.inferWriteTargets(function_id, plan.write, states.items);
                const previous = self.replacement_storage;
                defer self.replacement_storage = previous;
                const reference_slots = try self.writeReferenceSlots(function_id, plan.write, states.items);
                self.replacement_storage = .{ .cleanup = plan.cleanup, .write = plan.write, .targets = targets, .reference_slots = reference_slots };
                try self.inferInputPostStates(function_id, child, flow, exits);
            },
            .code_block, .value_sequence => |child| try self.inferInputPostStates(function_id, child, flow, exits),
            .break_statement, .continue_statement => {
                if (self.loop_post_effects) |transfers| {
                    const destination = if (node.content == .break_statement) &transfers.break_flow else &transfers.continue_flow;
                    try self.joinInputPostStateFlowBranch(destination, flow);
                }
                flow.reachable = false;
            },
            .abort_statement => flow.reachable = false,
            .auto_deinit_binding => |auto_id| try self.applyAutoDeinitInputPostStates(function_id, auto_id, states),
            else => try self.inferInputPostStatesExpression(function_id, node_id, states, exits),
        }
    }

    fn inferLoopPostStates(
        self: *Infer,
        function: graph_mod.GlobalFunctionId,
        loop: @import("finite_dataflow.zig").SemanticLoop,
        flow: *InputPostStateFlow,
        exits: *?std.array_list.Managed(facts.PlacePostState),
    ) anyerror!void {
        var observations = std.array_list.Managed(facts.InputPath).init(self.allocator);
        defer observations.deinit();
        const parent_observations = self.observation_sink;
        if (parent_observations != null) self.observation_sink = &observations;
        defer self.observation_sink = parent_observations;
        try self.inferInputPostStatesNode(function, loop.control.condition, flow, exits);
        if (loop.bodyIsUnreachable(self.graph)) return;
        flow.collapse();

        var transfers: LoopTransfersFor(InputPostStateFlow) = .{};
        defer transfers.deinit();
        const previous_loop = self.loop_post_effects;
        self.loop_post_effects = &transfers;
        defer self.loop_post_effects = previous_loop;

        var backedge = try flow.clone(self.allocator);
        defer backedge.deinit();
        try self.inferInputPostStates(function, loop.body, &backedge, exits);
        if (transfers.continue_flow) |*continued|
            try self.joinInputPostStateFallthrough(&backedge, &backedge, continued);
        for (loop.control.steps(.backedge)) |step| {
            if (!backedge.reachable) break;
            switch (step) {
                .none => {},
                .increment, .condition => |node| try self.inferInputPostStatesNode(function, node, &backedge, exits),
            }
        }

        if (parent_observations) |parent| {
            self.observation_sink = parent;
            for (observations.items) |path| {
                // Later iterations can observe a generation retired by a
                // previous backedge even when the source read precedes it.
                try self.recordStorageObservation(path, if (backedge.reachable) backedge.states.items else &.{});
            }
        }
        if (loop.literalCondition(self.graph) orelse false) {
            // Repeating paths have no false condition edge. They can
            // contribute observations, but only a break reaches the continuation.
            const broken = if (transfers.break_flow) |*exit| exit else {
                flow.reachable = false;
                return;
            };
            if (!backedge.reachable) {
                std.mem.swap(InputPostStateFlow, flow, broken);
                return;
            }
        }
        if (backedge.reachable) {
            try self.joinInputPostStates(&flow.states, &flow.states, &backedge.states);
            for (backedge.domains.items) |domain| try appendDomain(&flow.domains, domain);
        }
        if (transfers.break_flow) |*broken| {
            try self.joinInputPostStates(&flow.states, &flow.states, &broken.states);
            for (broken.domains.items) |domain| try appendDomain(&flow.domains, domain);
        }
        if (!self.selectedOutputUnchangedByLoops()) flow.outcome = .unknown;
    }

    fn inferInputPostStatesRange(
        self: *Infer,
        function_id: graph_mod.GlobalFunctionId,
        range: graph_mod.NodeRange,
        flow: *InputPostStateFlow,
        exits: *?std.array_list.Managed(facts.PlacePostState),
    ) anyerror!void {
        const previous_sink = self.post_domain_sink;
        self.post_domain_sink = &flow.domains;
        defer self.post_domain_sink = previous_sink;
        for (self.graph.node_refs.items[range.start..][0..range.len]) |node| {
            if (!flow.reachable) break;
            try self.inferInputPostStatesNode(function_id, node, flow, exits);
        }
    }

    fn recordStorageObservationConflict(self: *Infer, conflict: facts.StorageObservationConflict) !void {
        const sink = self.observation_conflict_sink orelse return;
        for (sink.items) |previous| {
            if (previous.kind == conflict.kind and previous.captures_reachable == conflict.captures_reachable and self.inputPathEqual(previous.incompatible, conflict.incompatible) and self.inputPathEqual(previous.observed, conflict.observed)) return;
        }
        try sink.append(conflict);
    }

    fn recordStorageObservation(self: *Infer, path: facts.InputPath, states: []const facts.PlacePostState) !void {
        const sink = self.observation_sink orelse return;
        try appendInputPath(sink, path);
        for (states) |state| {
            // Projections within one referent retain their own generations.
            // Distinct reference leaves can alias even inside one Args input.
            if (sameInputStorageAccess(state.target, path)) continue;
            if (!state.ends_previous_roots and !state.refreshes_storage_generation and state.initializedness == .initialized) continue;
            try self.recordStorageObservationConflict(.{ .incompatible = state.target, .observed = path });
        }
    }

    fn sameInputStorageAccess(left: facts.InputPath, right: facts.InputPath) bool {
        if (left.input_index != right.input_index or left.storage_domain != right.storage_domain) return false;
        var left_end: usize = 0;
        var right_end: usize = 0;
        for (left.projections, 0..) |projection, index| if (projection == .dereference) {
            left_end = index + 1;
        };
        for (right.projections, 0..) |projection, index| if (projection == .dereference) {
            right_end = index + 1;
        };
        if (left_end != right_end) return false;
        for (left.projections[0..left_end], right.projections[0..right_end]) |a, b| if (!a.eql(b)) return false;
        return true;
    }

    fn recordInputStorageObservation(self: *Infer, function_id: graph_mod.GlobalFunctionId, path: facts.InputPath, states: []const facts.PlacePostState) !void {
        // Erased anchors expose no value representation. Their ordinary live
        // dependency remains required, but they do not observe an incarnation
        // of an arbitrary value that may have occupied the backing storage.
        if (self.inputPathType(function_id, path)) |observed_type|
            if (types.isBuiltin(self.graph, observed_type, .Any)) return;
        const function = self.graph.function(function_id);
        if (path.input_index >= function.input.len) return;
        const ty = self.graph.fields.items[function.input.start + path.input_index].ty;
        // Reading a copied input field does not observe its caller's slot.
        // Only a pointer boundary (or an opaque domain) reaches shared storage.
        if (self.graph.semanticType(ty) != .pointer and path.storage_domain == null) {
            var dereferenced = false;
            for (path.projections) |projection| if (projection == .dereference) {
                dereferenced = true;
                break;
            };
            if (!dereferenced) return;
        }
        try self.recordStorageObservation(path, states);
    }

    fn storageObservationPaths(self: *Infer, function_id: graph_mod.GlobalFunctionId, node: graph_mod.GlobalNodeId) anyerror![]const facts.InputPath {
        const direct = try self.inferInputPaths(function_id, node);
        if (direct.len != 0) return direct;
        return switch (self.graph.node(node).content) {
            .struct_field_access => |access| self.projectInputPaths(try self.storageObservationPaths(function_id, access.value), .{ .field = access.field_index }),
            .choice_payload_access => |access| blk: {
                const ty = self.graph.node(access.value).ty orelse break :blk &.{};
                const index = self.variantIndex(ty, access.variant) orelse break :blk &.{};
                break :blk try self.projectInputPaths(try self.storageObservationPaths(function_id, access.value), .{ .variant = index });
            },
            .dereference => |access| self.projectEffectInputPaths(function_id, try self.inferExpression(function_id, access.pointer), &.{.dereference}, .place),
            .array_index => |access| self.projectInputPaths(try self.projectEffectInputPaths(function_id, try self.inferExpression(function_id, access.array_ptr), &.{.dereference}, .place), if (self.staticIndex(access.index)) |index| .{ .static_index = index } else .dynamic_index),
            else => &.{},
        };
    }

    fn inferInputPostStatesExpression(
        self: *Infer,
        function_id: graph_mod.GlobalFunctionId,
        node_id: graph_mod.GlobalNodeId,
        states: *std.array_list.Managed(facts.PlacePostState),
        exits: *?std.array_list.Managed(facts.PlacePostState),
    ) anyerror!void {
        const node = self.graph.node(node_id);
        switch (node.content) {
            .value_sequence, .replacement, .pointer_assignment, .struct_field_store, .array_store => {
                // Statements used as expressions retain the same captured
                // destinations, post-states and domain effects as block nodes.
                var flow = InputPostStateFlow.init(self.allocator);
                flow.states.deinit();
                flow.states = states.*;
                defer states.* = flow.states;
                defer flow.domains.deinit();
                if (self.post_domain_sink) |sink| try flow.domains.appendSlice(sink.items);
                try self.inferInputPostStatesNode(function_id, node_id, &flow, exits);
                if (self.post_domain_sink) |sink| for (flow.domains.items) |domain| try appendDomain(sink, domain);
            },
            .move_value, .denied_implicit_copy => |value| try self.inferInputPostStatesExpression(function_id, value, states, exits),
            .address_of => |value| {
                try self.markAddressedOutput(function_id, value);
                try self.inferInputPostStatesExpression(function_id, value, states, exits);
            },
            .dereference => |value| try self.inferInputPostStatesExpression(function_id, value.pointer, states, exits),
            .struct_value_literal => |literal| {
                for (self.graph.value_fields.items[literal.fields.start..][0..literal.fields.len]) |field|
                    try self.inferInputPostStatesExpression(function_id, field.value, states, exits);
            },
            .list_literal => |literal| {
                for (self.graph.node_refs.items[literal.elements.start..][0..literal.elements.len]) |element|
                    try self.inferInputPostStatesExpression(function_id, element, states, exits);
            },
            .array_literal => |literal| {
                for (self.graph.node_refs.items[literal.elements.start..][0..literal.elements.len]) |element|
                    try self.inferInputPostStatesExpression(function_id, element, states, exits);
            },
            .choice_literal => |literal| {
                const forwarded = self.forwarded_outcome;
                defer self.forwarded_outcome = forwarded;
                self.forwarded_outcome = null;
                if (forwarded) |selector| if (selector.parent_variants.len != 0) {
                    if ((self.variantIndex(literal.choice_type, literal.variant) orelse 0) == selector.parent_variants[0]) {
                        var inner = selector;
                        inner.parent_variants = inner.parent_variants[1..];
                        self.forwarded_outcome = inner;
                    }
                };
                if (literal.payload) |payload| try self.inferInputPostStatesExpression(function_id, payload, states, exits);
            },
            .struct_field_access => |access| {
                const previous = self.suppressed_observation;
                self.suppressed_observation = access.value;
                defer self.suppressed_observation = previous;
                try self.inferInputPostStatesExpression(function_id, access.value, states, exits);
            },
            .choice_payload_access => |access| {
                const previous = self.suppressed_observation;
                self.suppressed_observation = access.value;
                defer self.suppressed_observation = previous;
                try self.inferInputPostStatesExpression(function_id, access.value, states, exits);
            },
            .array_index => |index| {
                try self.inferInputPostStatesExpression(function_id, index.array_ptr, states, exits);
                try self.inferInputPostStatesExpression(function_id, index.index, states, exits);
            },
            .explicit_cast => |cast| try self.inferInputPostStatesExpression(function_id, cast.value, states, exits),
            .binary_operation => |operation| {
                try self.inferInputPostStatesExpression(function_id, operation.left, states, exits);
                try self.inferInputPostStatesExpression(function_id, operation.right, states, exits);
            },
            .comparison => |comparison| {
                try self.inferInputPostStatesExpression(function_id, comparison.left, states, exits);
                try self.inferInputPostStatesExpression(function_id, comparison.right, states, exits);
            },
            .logical_operation => |operation| {
                try self.inferInputPostStatesExpression(function_id, operation.left, states, exits);
                try self.inferConditionalInputPostStatesExpression(function_id, operation.right, states, exits);
            },
            .nullable_unwrap_or => |unwrap_id| {
                const unwrap = self.graph.nullable_unwraps.items[@intFromEnum(unwrap_id)];
                try self.inferInputPostStatesExpression(function_id, unwrap.nullable_value, states, exits);
                try self.inferConditionalInputPostStatesExpression(function_id, unwrap.fallback_value, states, exits);
            },
            .error_propagation => |propagation_id| {
                const propagation = self.graph.error_propagations.items[@intFromEnum(propagation_id)];
                try self.inferPropagationPostStates(function_id, propagation, null, states, exits);
            },
            .function_call => |call| {
                const forwarded = self.forwarded_outcome;
                self.forwarded_outcome = null;
                if (call.callee_value) |value| try self.inferInputPostStatesExpression(function_id, value, states, exits);
                try self.inferInputPostStatesExpression(function_id, call.input, states, exits);
                self.forwarded_outcome = if (self.selected_forward) |origin| if (origin.call == node_id) origin.selector else forwarded else forwarded;
                const previous_leaf = self.forwarded_leaf_selected;
                self.forwarded_leaf_selected = false;
                try self.applyInputPostStatesFromFunctionCall(function_id, call.callee, call.input, states, node_id);
                if (self.selected_forward) |origin| if (origin.call == node_id and self.forwarded_leaf_selected) {
                    self.selected_forward_applied = true;
                };
                self.forwarded_leaf_selected = previous_leaf;
                self.forwarded_outcome = forwarded;
            },
            .virtual_call => |virtual_call_id| {
                const call = self.graph.virtual_calls.items[@intFromEnum(virtual_call_id)];
                const forwarded = self.forwarded_outcome;
                self.forwarded_outcome = null;
                try self.inferInputPostStatesExpression(function_id, call.handle, states, exits);
                try self.inferInputPostStatesExpression(function_id, call.input, states, exits);
                self.forwarded_outcome = if (self.selected_forward) |origin| if (origin.call == node_id) origin.selector else forwarded else forwarded;
                const previous_leaf = self.forwarded_leaf_selected;
                self.forwarded_leaf_selected = false;
                if (try self.virtualSummary(call.safety_methods)) |summary|
                    try self.applyInputPostStatesFromSummary(function_id, summary, call.input, states, null, null);
                if (self.selected_forward) |origin| if (origin.call == node_id and self.forwarded_leaf_selected) {
                    self.selected_forward_applied = true;
                };
                self.forwarded_leaf_selected = previous_leaf;
                self.forwarded_outcome = forwarded;
            },
            .virtualize => |virtualize_id| try self.inferInputPostStatesExpression(
                function_id,
                self.graph.virtualizes.items[@intFromEnum(virtualize_id)].value,
                states,
                exits,
            ),

            else => {},
        }
        if (self.suppressed_observation != node_id) switch (node.content) {
            .struct_field_access, .choice_payload_access => {
                for (try self.storageObservationPaths(function_id, node_id)) |path|
                    try self.recordInputStorageObservation(function_id, path, states.items);
            },
            .dereference, .array_index => {
                for (try self.storageObservationPaths(function_id, node_id)) |path|
                    try self.recordInputStorageObservation(function_id, path, states.items);
            },
            else => {},
        };
    }

    // An assignment can be overwritten later. Keep both selected and other
    // callee outcomes here, rather than assuming that this is the final write.
    fn inferOutputCallAssignment(self: *Infer, function: graph_mod.GlobalFunctionId, binding: graph_mod.GlobalBindingId, value: graph_mod.GlobalNodeId, flow: *InputPostStateFlow, exits: *?std.array_list.Managed(facts.PlacePostState)) anyerror!bool {
        const selected = self.selected_outcome orelse return false;
        if (binding != selected.binding or selected.parent_variants.len != 0 or self.addressed_outputs.contains(binding)) return false;
        const variants = types.variants(self.graph, self.graph.binding(binding).ty) orelse return false;
        if (!try self.prepareOutcomeCall(function, value, &flow.states, exits)) return false;
        var joined = InputPostStateFlow.init(self.allocator);
        defer joined.deinit();
        joined.reachable = false;
        for ([_]OutcomeClass{ .selected, .other }) |outcome| {
            if (outcome == .other and variants.len <= 1) continue;
            var branch = try flow.clone(self.allocator);
            defer branch.deinit();
            branch.outcome = outcome;
            const previous_sink = self.post_domain_sink;
            self.post_domain_sink = &branch.domains;
            defer self.post_domain_sink = previous_sink;
            // The complement keeps conservative effects. There is no need to
            // enumerate all unrelated variants to retain a sound alternative.
            try self.applySelectedCallPostStates(function, value, if (outcome == .selected) selected.variant_index else null, &branch.states);
            try self.joinInputPostStateFallthrough(&joined, &joined, &branch);
        }
        std.mem.swap(InputPostStateFlow, flow, &joined);
        return true;
    }

    fn selectedOutputUnchangedByLoops(self: *const Infer) bool {
        const selected = self.selected_outcome orelse return false;
        const activation = self.cleanup orelse return false;
        for (activation.output_bindings, 0..) |binding, index|
            if (binding == selected.binding) return !activation.loop_assigned[index];
        return false;
    }

    // Arguments execute before the result discriminant is known. Analyze them
    // once, then apply the selected callee effects independently to both exits.
    // Previously evaluated results retain their conservative effects; observing
    // their tag here never restores a pre-call caller snapshot.
    fn prepareOutcomeCall(self: *Infer, function: graph_mod.GlobalFunctionId, node: graph_mod.GlobalNodeId, states: *std.array_list.Managed(facts.PlacePostState), exits: *?std.array_list.Managed(facts.PlacePostState)) anyerror!bool {
        switch (self.graph.node(node).content) {
            .function_call => |call| {
                if (self.graph.function(call.callee).output.len != 1) return false;
                if (call.callee_value) |value| try self.inferInputPostStatesExpression(function, value, states, exits);
                try self.inferInputPostStatesExpression(function, call.input, states, exits);
            },
            .virtual_call => |id| {
                const call = self.graph.virtual_calls.items[@intFromEnum(id)];
                const contract = self.graph.virtual_registries.items[@intFromEnum(call.safety_methods)].safety_contract orelse return false;
                if (contract.output_count != 1) return false;
                try self.inferInputPostStatesExpression(function, call.handle, states, exits);
                try self.inferInputPostStatesExpression(function, call.input, states, exits);
            },
            else => return false,
        }
        return true;
    }

    fn applySelectedCallPostStates(self: *Infer, function: graph_mod.GlobalFunctionId, node: graph_mod.GlobalNodeId, variant: ?u32, states: *std.array_list.Managed(facts.PlacePostState)) !void {
        const previous = self.forwarded_outcome;
        const previous_leaf = self.forwarded_leaf_selected;
        defer self.forwarded_outcome = previous;
        defer self.forwarded_leaf_selected = previous_leaf;
        self.forwarded_outcome = if (variant) |tag| .{ .output_index = 0, .variant_index = tag } else null;
        switch (self.graph.node(node).content) {
            .function_call => |call| try self.applyInputPostStatesFromFunctionCall(function, call.callee, call.input, states, node),
            .virtual_call => |id| {
                const call = self.graph.virtual_calls.items[@intFromEnum(id)];
                if (try self.virtualSummary(call.safety_methods)) |summary|
                    try self.applyInputPostStatesFromSummary(function, summary, call.input, states, null, null);
            },
            else => unreachable,
        }
    }

    fn inferPropagationPostStates(self: *Infer, function: graph_mod.GlobalFunctionId, propagation: anytype, context: ?graph_mod.GlobalNodeId, states: *std.array_list.Managed(facts.PlacePostState), exits: *?std.array_list.Managed(facts.PlacePostState)) anyerror!void {
        const source_type = self.graph.node(propagation.errable_value).ty orelse return error.InvalidErrorPropagation;
        const ok = self.variantIndex(source_type, propagation.ok_variant) orelse return error.InvalidErrorPropagation;
        const failed = self.variantIndex(source_type, propagation.error_variant) orelse return error.InvalidErrorPropagation;
        const direct = try self.prepareOutcomeCall(function, propagation.errable_value, states, exits);
        if (!direct) try self.inferInputPostStatesExpression(function, propagation.errable_value, states, exits);
        var error_flow = InputPostStateFlow.init(self.allocator);
        defer error_flow.deinit();
        try error_flow.states.appendSlice(states.items);
        if (self.post_domain_sink) |sink| try error_flow.domains.appendSlice(sink.items);
        if (self.selected_outcome) |selected| {
            // Propagation returns the function's single Errable output. Other
            // selectors cannot inherit a tag just because its spelling agrees.
            if (self.graph.function(function).output.len == 1 and selected.output_index == 0 and selected.parent_variants.len == 0)
                error_flow.outcome = self.classifyOutcome(self.variantIndex(propagation.propagated_errable_type, propagation.propagated_error_variant), false);
        }
        {
            const previous_sink = self.post_domain_sink;
            self.post_domain_sink = &error_flow.domains;
            defer self.post_domain_sink = previous_sink;
            if (direct) try self.applySelectedCallPostStates(function, propagation.errable_value, failed, &error_flow.states);
            if (context) |value| try self.inferInputPostStatesExpression(function, value, &error_flow.states, exits);
            try self.inferInputPostStatesRange(function, propagation.cleanup_nodes, &error_flow, exits);
        }
        if (error_flow.reachable) try self.recordOutcomeExit(exits, &error_flow);
        if (direct) try self.applySelectedCallPostStates(function, propagation.errable_value, ok, states);
    }

    fn inferConditionalInputPostStatesExpression(
        self: *Infer,
        function_id: graph_mod.GlobalFunctionId,
        node_id: graph_mod.GlobalNodeId,
        states: *std.array_list.Managed(facts.PlacePostState),
        exits: *?std.array_list.Managed(facts.PlacePostState),
    ) !void {
        var executed = try self.cloneInputPostStates(states);
        defer executed.deinit();
        try self.inferInputPostStatesExpression(function_id, node_id, &executed, exits);
        var skipped = try self.cloneInputPostStates(states);
        defer skipped.deinit();
        try self.joinInputPostStates(states, &executed, &skipped);
    }

    fn applyInputPostStatesFromFunctionCall(
        self: *Infer,
        function_id: graph_mod.GlobalFunctionId,
        callee: graph_mod.GlobalFunctionId,
        input: graph_mod.GlobalNodeId,
        states: *std.array_list.Managed(facts.PlacePostState),
        capture_call: graph_mod.GlobalNodeId,
    ) !void {
        const arguments = self.structArguments(input) orelse return;
        const callee_function = self.graph.function(callee);
        const input_transfer = primitive_transfer.forPrimitive(callee_function.safety_primitive).input;
        switch (input_transfer) {
            .consume_opaque_owner => {
                if (primitive_transfer.opaqueMoveOperands(callee_function.safety_primitive, arguments.len)) |operands| {
                    const targets = try self.inferInputPaths(function_id, arguments[operands.owner].value);
                    const storage = if (operands.storage) |storage_index| blk: {
                        const storage_targets = try self.inferInputPaths(function_id, arguments[storage_index].value);
                        break :blk if (storage_targets.len == 1) storage_targets[0] else null;
                    } else null;
                    try self.recordOpaqueOwnershipConsumption(states, targets, .definite, storage);
                }
                return;
            },
            .ignore => return,
            .none, .relocate => {},
        }
        if (input_transfer == .relocate) {
            if (arguments.len != 2) return;
            const source_targets = try self.inferInputPaths(function_id, arguments[0].value);
            const destination_targets = try self.inferInputPaths(function_id, arguments[1].value);
            for (source_targets) |source| {
                const retired = try self.relocationSourcePost(source);
                try self.recordInputPostState(states, &.{retired.target}, value_state.Initialization.fromLegacy(retired.initializedness), retired.value, false, false, false, false, .preserved);
                for (destination_targets) |destination| {
                    const initialized = try self.relocationDestinationPost(source, destination);
                    try self.recordInputPostState(
                        states,
                        &.{initialized.target},
                        value_state.Initialization.fromLegacy(initialized.initializedness),
                        initialized.value,
                        initialized.ends_previous_roots,
                        initialized.refreshes_storage_generation,
                        initialized.requires_available_destination,
                        initialized.may_repopulate_opaque_storage,
                        .definite,
                    );
                }
            }
            return;
        }
        const summary = self.engine.summaryFor(callee) orelse return;
        try self.applyInputPostStatesFromSummary(function_id, summary, input, states, null, capture_call);
    }

    fn selectForwardedEffects(self: *Infer, summary: facts.SafetySummary, selected: facts.OutcomePostStates) !facts.SafetySummary {
        var result = summary;
        result.opaque_storage_empties = try std.mem.concat(self.allocator, facts.InputPath, &.{ summary.opaque_storage_empties, selected.opaque_storage_empties });
        result.completed_executions = try std.mem.concat(self.allocator, facts.InputPath, &.{ summary.completed_executions, selected.completed_executions });
        if (summary.outputs.len == 1) {
            result.input_post_states = selected.input_post_states;
            result.invalidated_domains = selected.invalidated_domains;
            return result;
        }
        // One output can refine only its own effects. Retain the may-union for
        // unrelated outputs and shared targets instead of inventing correlation.
        var states = std.array_list.Managed(facts.PlacePostState).init(self.allocator);
        for (summary.input_post_states) |state| {
            var governed = false;
            var shared = false;
            for (summary.outcome_post_states) |outcome| {
                if (self.findInputPostState(outcome.input_post_states, state.target) == null) continue;
                if (outcome.output_index == selected.output_index) governed = true else shared = true;
            }
            if (!governed or shared) try states.append(state);
        }
        for (selected.input_post_states) |state| {
            if (self.findInputPostState(states.items, state.target) == null) try states.append(state);
        }
        var domains = std.array_list.Managed(facts.InputDomain).init(self.allocator);
        for (summary.invalidated_domains) |domain| {
            var governed = false;
            var shared = false;
            for (summary.outcome_post_states) |outcome| for (outcome.invalidated_domains) |effect| {
                if (effect.domain_index != domain.domain_index or !self.inputPathEqual(effect.path, domain.path)) continue;
                if (outcome.output_index == selected.output_index) governed = true else shared = true;
            };
            if (!governed or shared) try appendDomain(&domains, domain);
        }
        for (selected.invalidated_domains) |domain| try appendDomain(&domains, domain);
        result.input_post_states = try states.toOwnedSlice();
        result.invalidated_domains = try domains.toOwnedSlice();
        return result;
    }

    fn applyInputPostStatesFromSummary(
        self: *Infer,
        function_id: graph_mod.GlobalFunctionId,
        summary: facts.SafetySummary,
        input: graph_mod.GlobalNodeId,
        states: *std.array_list.Managed(facts.PlacePostState),
        override: ?SymbolicInputOverride,
        capture_call: ?graph_mod.GlobalNodeId,
    ) !void {
        const arguments = self.structArguments(input) orelse return;
        var selected = summary;
        if (self.forwarded_outcome) |selector| {
            // Forwarding a single choice keeps one selector. No correlation is
            // inferred merely because unrelated outputs use the same tag names.
            for (summary.outcome_post_states) |outcome| {
                if (outcome.output_index == selector.output_index and outcome.variant_index == selector.variant_index and std.mem.eql(u32, outcome.parent_variants, selector.parent_variants)) {
                    self.forwarded_leaf_selected = true;
                    selected = try self.selectForwardedEffects(summary, outcome);
                    break;
                }
            }
        }
        try self.applyInputPostStatesFromArguments(function_id, selected, arguments, states, override, capture_call);
    }

    fn applyInputPostStatesFromArguments(
        self: *Infer,
        function_id: graph_mod.GlobalFunctionId,
        summary: facts.SafetySummary,
        arguments: []const graph_mod.ValueField,
        states: *std.array_list.Managed(facts.PlacePostState),
        override: ?SymbolicInputOverride,
        capture_call: ?graph_mod.GlobalNodeId,
    ) !void {
        if (self.observation_sink != null) {
            for (summary.storage_observations) |path| {
                // Automatic cleanup observes its receiver only behind the
                // selected initialization guard; auxiliary arguments still read.
                if (override) |receiver| if (path.input_index == receiver.input_index) continue;
                for (try self.substituteRequiredInputPath(function_id, path, arguments, override)) |observed|
                    try self.recordInputStorageObservation(function_id, observed, states.items);
            }
            for (summary.storage_observation_conflicts) |conflict| {
                const consumed = if (conflict.incompatible.storage_domain != null)
                    try self.substituteRequiredInputPath(function_id, conflict.incompatible, arguments, override)
                else
                    try self.substituteInputPath(function_id, conflict.incompatible, arguments, override, .place);
                const observed = if (conflict.observed.storage_domain != null)
                    try self.substituteRequiredInputPath(function_id, conflict.observed, arguments, override)
                else
                    try self.substituteInputPath(function_id, conflict.observed, arguments, override, .place);
                for (consumed) |left| for (observed) |right| try self.recordStorageObservationConflict(.{ .incompatible = left, .observed = right, .kind = conflict.kind, .captures_reachable = conflict.captures_reachable });
            }
        }
        for (summary.invalidated_domains) |domain| {
            var resolved = false;
            if (domain.path.input_index < arguments.len) {
                const argument = arguments[domain.path.input_index].value;
                const value = (try self.localPointeeEffect(function_id, argument)) orelse try self.inferExpression(function_id, argument);
                for (value.domain_values) |mapped| if (mapped.domain_index == domain.domain_index) {
                    try self.recordInputPostState(states, mapped.value.input_generation_dependencies, .{ .initialized = true }, .{}, false, true, false, false, .preserved);
                    for (mapped.value.input_domains) |input| try appendDomain(self.post_domain_sink orelse &self.domain_invalidations, input);
                    resolved = true;
                };
            }
            if (!resolved) {
                const paths = try self.substituteRequiredInputPath(function_id, domain.path, arguments, override);
                for (paths) |path| try appendDomain(self.post_domain_sink orelse &self.domain_invalidations, .{ .path = path, .domain_index = domain.domain_index });
            }
        }
        if (summary.input_post_states.len == 0) return;
        var argument_buffer: [4]ArgumentFacts = undefined;
        var entry = try SubstitutionContext.init(self, function_id, arguments, &argument_buffer);
        defer entry.deinit(&argument_buffer);
        const may_promote = self.captureArgumentsMayPromote(arguments);
        const mapped_targets = try self.allocator.alloc([]const facts.InputPath, summary.input_post_states.len);
        defer self.allocator.free(mapped_targets);
        const mapped_references = try self.allocator.alloc(?[]const facts.InputPath, summary.input_post_states.len);
        defer self.allocator.free(mapped_references);
        const mapped_values = try self.allocator.alloc(facts.ValueEffect, summary.input_post_states.len);
        defer self.allocator.free(mapped_values);
        // All destinations and values refer to the same entry snapshot.
        // A post-state that retargets a reference must not affect how a
        // sibling post-state reads through the former reference.
        for (summary.input_post_states, 0..) |post, index| {
            mapped_targets[index] = try self.currentReferenceTargets(try self.substituteInputPath(function_id, post.target, arguments, override, .place), states.items);
            mapped_references[index] = null;
            if (post.reference_targets) |references| {
                var mapped = std.array_list.Managed(facts.InputPath).init(self.allocator);
                for (references) |reference| {
                    const sources = try self.substituteInputPath(function_id, reference, arguments, override, .place);
                    for (try self.currentReferenceTargets(sources, states.items)) |source| try appendInputPath(&mapped, source);
                }
                if (mapped.items.len != 0) mapped_references[index] = try mapped.toOwnedSlice();
            }
            if (post.target.input_index >= arguments.len or post.opaque_ownership != .none) continue;
            const post_value = if (capture_call) |call|
                try self.rebaseFreshSources(post.value, call)
            else
                post.value;
            const substituted = try self.substituteOutputInContext(post_value, override, &entry);
            mapped_values[index] = try self.captureCallPhases(function_id, capture_call, substituted, may_promote);
        }
        for (summary.input_post_states, 0..) |post_state, post_index| {
            if (post_state.target.input_index >= arguments.len) continue;
            const targets = mapped_targets[post_index];
            if (post_state.opaque_ownership != .none) {
                const storage = if (post_state.opaque_storage) |opaque_storage| blk: {
                    if (opaque_storage.input_index >= arguments.len) break :blk null;
                    const mapped = try self.substituteRequiredInputPath(
                        function_id,
                        opaque_storage,
                        arguments,
                        override,
                    );
                    break :blk if (mapped.len == 1) mapped[0] else null;
                } else null;
                try self.recordOpaqueOwnershipConsumption(
                    states,
                    targets,
                    post_state.opaque_ownership,
                    storage,
                );
                continue;
            }
            try self.recordInputPostState(
                states,
                targets,
                post_state.initializationFacts(),
                mapped_values[post_index],
                post_state.ends_previous_roots,
                post_state.refreshes_storage_generation,
                post_state.requires_available_destination,
                post_state.may_repopulate_opaque_storage,
                post_state.initialization,
            );
            self.setReferenceTargets(states, targets, mapped_references[post_index], post_state.reference_refresh);
        }
    }

    fn applyAutoDeinitInputPostStates(
        self: *Infer,
        function_id: graph_mod.GlobalFunctionId,
        auto_id: graph_mod.GlobalAutoDeinitId,
        states: *std.array_list.Managed(facts.PlacePostState),
    ) !void {
        if (self.cleanup) |active| if (!active.roots.contains(auto_id)) return;
        const cleanup = self.graph.auto_deinits.items[@intFromEnum(auto_id)];
        const binding_effect = if (self.replacement_storage) |replacement| blk: {
            if (replacement.cleanup == auto_id) break :blk facts.ValueEffect{ .input_place_values = replacement.targets };
            break :blk if (cleanup.targetNode()) |target| try self.inferExpression(function_id, target) else if (self.bindings.get(cleanup.ownerBinding().?)) |effect| effect.* else null;
        } else if (cleanup.targetNode()) |target| try self.inferExpression(function_id, target) else if (self.bindings.get(cleanup.ownerBinding().?)) |effect| effect.* else null;
        try self.applyCleanupInputPostStates(function_id, cleanup.deinit_fn, cleanup.input, cleanup.self_field_index, cleanup.fields, binding_effect, states);
        // A replacement retires the captured destination's old incarnation.
        // Receiver overrides deliberately omit whole-value consumption for
        // lexical cleanup, so preserve this storage effect explicitly. Capture
        // its identity before RHS inference, just like both executable backends.
        if (self.replacement_storage) |replacement| if (replacement.cleanup == auto_id) {
            try self.recordInputPostState(states, replacement.targets, .{ .deinitialized = true }, .{}, true, false, false, false, .preserved);
        };
    }

    fn applyCleanupInputPostStates(self: *Infer, function_id: graph_mod.GlobalFunctionId, callee: ?graph_mod.GlobalFunctionId, input_node: ?graph_mod.GlobalNodeId, self_index: u32, fields: primitives.Range(graph_mod.GlobalAutoDeinitFieldId), receiver: ?facts.ValueEffect, states: *std.array_list.Managed(facts.PlacePostState)) anyerror!void {
        // Whole destruction clears all child flags. Fallback fields describe
        // the other branch, so definite effects must survive a join, not a
        // sequential application of both alternatives.
        const alternative = callee != null and fields.len != 0;
        var whole = std.array_list.Managed(facts.PlacePostState).init(self.allocator);
        defer whole.deinit();
        if (alternative) try whole.appendSlice(states.items);
        const selected = if (alternative) &whole else states;
        if (callee) |deinit_fn| if (input_node) |input| {
            if (self.engine.summaryFor(deinit_fn)) |summary|
                try self.applyInputPostStatesFromSummary(
                    function_id,
                    summary,
                    input,
                    selected,
                    if (receiver) |effect| .{ .input_index = self_index, .effect = effect } else null,
                    null,
                );
        };
        if (receiver) |effect|
            try self.applyAutoDeinitFieldInputPostStates(function_id, fields, states, effect);
        if (alternative) try self.joinInputPostStates(states, &whole, states);
    }

    fn applyAutoDeinitFieldInputPostStates(
        self: *Infer,
        function_id: graph_mod.GlobalFunctionId,
        field_range: primitives.Range(graph_mod.GlobalAutoDeinitFieldId),
        states: *std.array_list.Managed(facts.PlacePostState),
        parent_effect: facts.ValueEffect,
    ) !void {
        for (self.graph.auto_deinit_fields.items[field_range.start..][0..field_range.len], 0..) |field, index| {
            if (self.cleanup) |active| if (!active.fields.contains(@enumFromInt(field_range.start + @as(u32, @intCast(index))))) continue;
            if (field.is_variant) if (parent_effect.known_choice_variant) |active| {
                if (active != field.field_index) continue;
            };
            if (field.repeat_count == 0) continue;
            const field_effect = try self.projectValueEffect(parent_effect, if (field.repeat_count != null)
                .dynamic_index
            else if (field.is_variant)
                .{ .variant = field.field_index }
            else
                .{ .field = field.field_index });
            try self.applyCleanupInputPostStates(function_id, field.deinit_fn, field.input, field.self_field_index, field.fields, field_effect, states);
        }
    }

    fn recordInputPostState(
        self: *Infer,
        states: *std.array_list.Managed(facts.PlacePostState),
        targets: []const facts.InputPath,
        possibilities: value_state.Initialization,
        value: facts.ValueEffect,
        ends_roots: bool,
        refreshes_storage_generation: bool,
        requires_available_destination: bool,
        may_repopulate_opaque_storage: bool,
        initialization: facts.PlacePostState.Initialization,
    ) !void {
        const initializedness = possibilities.toLegacy();
        if (targets.len > 1 and initialization == .definite and initializedness == .initialized) {
            // For each candidate the write can also leave the slot untouched.
            // Join against the incoming contents before publishing the value.
            var written = std.array_list.Managed(facts.PlacePostState).init(self.allocator);
            defer written.deinit();
            var joined = std.array_list.Managed(facts.PlacePostState).init(self.allocator);
            defer joined.deinit();
            try joined.appendSlice(states.items);
            for (targets) |target| {
                written.clearRetainingCapacity();
                try written.appendSlice(states.items);
                try self.recordInputPostState(&written, &.{target}, possibilities, value, ends_roots, refreshes_storage_generation, requires_available_destination, may_repopulate_opaque_storage, initialization);
                try self.joinInputPostStates(&joined, &joined, &written);
            }
            std.mem.swap(std.array_list.Managed(facts.PlacePostState), states, &joined);
            return;
        }
        const selected_initialization = if (targets.len > 1 and initialization == .definite) facts.PlacePostState.Initialization.possible else initialization;
        for (targets) |target| {
            // A definite aggregate write also replaces its embedded storage.
            // Keep earlier generation-ending facts, but do not leave consumed
            // descendants describing the previous value. Dereferences cross
            // into borrowed storage; variant and dynamic-index paths likewise
            // need their own conditional initialization facts.
            if (initializedness == .initialized and selected_initialization == .definite) {
                for (states.items) |*existing| {
                    if (existing.target.projections.len <= target.projections.len or
                        !self.inputPathPrefix(target, existing.target)) continue;
                    const suffix = existing.target.projections[target.projections.len..];
                    var projected = value;
                    var embedded = true;
                    for (suffix) |projection| {
                        if (projection != .field and projection != .static_index) {
                            embedded = false;
                            break;
                        }
                        projected = try self.projectValueEffect(projected, projection);
                    }
                    if (!embedded) continue;
                    existing.refreshes_storage_generation = existing.refreshes_storage_generation or
                        existing.initializedness != .initialized;
                    existing.setInitializationFacts(.{ .initialized = true });
                    existing.initialization = .definite;
                    existing.value = projected;
                    existing.reference_targets = null;
                    existing.reference_refresh = false;
                }
            }
            var existing_state: ?*facts.PlacePostState = null;
            for (states.items) |*existing| if (self.inputPathEqual(existing.target, target)) {
                existing_state = existing;
                break;
            };
            var post: facts.PlacePostState = .{
                .target = target,
                .initializedness = initializedness,
                .value = value,
                .ends_previous_roots = ends_roots,
                .refreshes_storage_generation = refreshes_storage_generation,
                .requires_available_destination = requires_available_destination,
                .initialization = selected_initialization,
                .may_repopulate_opaque_storage = may_repopulate_opaque_storage,
            };
            post.setInitializationFacts(possibilities);
            if (existing_state) |existing| {
                const was_deinitialized = existing.initializedness != .initialized;
                existing.initialization = if (initializedness != .initialized)
                    .preserved
                else if (selected_initialization == .definite or (!was_deinitialized and existing.initialization == .definite))
                    .definite
                else if (selected_initialization == .possible or existing.initialization == .possible)
                    .possible
                else
                    .preserved;
                existing.setInitializationFacts(post.initializationAfter(existing.initializationFacts()));
                existing.value = value;
                existing.reference_targets = null;
                existing.reference_refresh = false;
                existing.ends_previous_roots = existing.ends_previous_roots or ends_roots;
                existing.refreshes_storage_generation =
                    existing.refreshes_storage_generation or
                    refreshes_storage_generation or
                    (was_deinitialized and initializedness == .initialized);
                existing.requires_available_destination =
                    existing.requires_available_destination or requires_available_destination;
                existing.may_repopulate_opaque_storage =
                    existing.may_repopulate_opaque_storage or may_repopulate_opaque_storage;
            } else {
                try states.append(post);
            }
        }
    }

    fn recordOpaqueOwnershipConsumption(
        self: *Infer,
        states: *std.array_list.Managed(facts.PlacePostState),
        targets: []const facts.InputPath,
        consumption: facts.OpaqueOwnershipConsumption,
        storage: ?facts.InputPath,
    ) !void {
        for (targets) |target| {
            var existing_state: ?*facts.PlacePostState = null;
            for (states.items) |*existing| if (self.inputPathEqual(existing.target, target)) {
                existing_state = existing;
                break;
            };
            if (existing_state) |existing| {
                existing.opaque_ownership = consumption;
                existing.opaque_storage = storage;
            } else try states.append(.{
                .target = target,
                .initializedness = .initialized,
                .opaque_ownership = consumption,
                .opaque_storage = storage,
            });
        }
    }

    fn joinUntouchedReferenceTargets(self: *Infer, state: facts.PlacePostState) !?[]const facts.InputPath {
        const references = state.reference_targets orelse return null;
        // The untouched branch still contains the reference observed on entry.
        // Keep it alongside the branch that installed a different target.
        const entry = try self.projectInputPaths(&.{state.target}, .dereference);
        return try self.union_input_paths(references, entry);
    }

    fn postStateValueType(self: *Infer, target: facts.InputPath) ?graph_mod.GlobalTypeId {
        if (target.storage_domain != null) return null;
        const ty = self.inputPathType(self.post_state_function orelse return null, target) orelse return null;
        // For a record of scalars, the selected structural path determines
        // how to project a preserved entry value into its replacement.
        // Opaque or reference-bearing aggregates retain their weaker join.
        if (self.graph.semanticType(ty) == .builtin) return ty;
        const fields = types.fields(self.graph, ty) orelse return null;
        for (self.graph.fields.items[fields.start..][0..fields.len]) |field| {
            if (!self.isNumericContents(field.ty)) return null;
        }
        return ty;
    }

    fn joinInputPostStates(
        self: *Infer,
        destination: *std.array_list.Managed(facts.PlacePostState),
        left: *const std.array_list.Managed(facts.PlacePostState),
        right: *const std.array_list.Managed(facts.PlacePostState),
    ) !void {
        var joined = std.array_list.Managed(facts.PlacePostState).init(self.allocator);
        defer joined.deinit();

        for (left.items) |left_state| {
            var merged = left_state;
            if (self.findInputPostState(right.items, left_state.target)) |right_state| {
                merged.initialization = if (left_state.initialization == right_state.initialization) left_state.initialization else .possible;
                merged.setInitializationFacts(left_state.initializationFacts().join(right_state.initializationFacts()));
                merged.value = try self.joinStorageAlternatives(self.postStateValueType(left_state.target), left_state.value, right_state.value);
                merged.reference_refresh = left_state.reference_refresh and right_state.reference_refresh;
                merged.reference_targets = if (left_state.reference_targets != null and right_state.reference_targets != null)
                    try self.union_input_paths(left_state.reference_targets.?, right_state.reference_targets.?)
                else
                    null;
                merged.ends_previous_roots = left_state.ends_previous_roots or right_state.ends_previous_roots;
                merged.refreshes_storage_generation =
                    left_state.refreshes_storage_generation or right_state.refreshes_storage_generation;
                merged.requires_available_destination =
                    left_state.requires_available_destination or right_state.requires_available_destination;
                merged.may_repopulate_opaque_storage =
                    left_state.may_repopulate_opaque_storage or right_state.may_repopulate_opaque_storage;
                self.joinOpaqueOwnershipEffect(&merged, left_state, right_state);
            } else {
                merged.reference_targets = try self.joinUntouchedReferenceTargets(left_state);
                merged.reference_refresh = false;
                if (merged.initialization != .preserved) merged.initialization = .possible;
                // An untouched relocation destination remains available. It
                // contributes no initialized value to the joined post-state.
                if (left_state.initializedness != .initialized or left_state.requires_available_destination) {
                    merged.setInitializationFacts(.fromLegacy(.maybe_initialized));
                } else {
                    merged.value = try self.joinStorageAlternatives(
                        self.postStateValueType(left_state.target),
                        left_state.value,
                        try self.inputPlaceValueEffect(left_state.target),
                    );
                }
                self.joinOpaqueOwnershipEffect(
                    &merged,
                    left_state,
                    .{ .target = left_state.target, .initializedness = .initialized },
                );
            }
            try joined.append(merged);
        }

        for (right.items) |right_state| {
            if (self.findInputPostState(left.items, right_state.target) != null) continue;
            var merged = right_state;
            merged.reference_targets = try self.joinUntouchedReferenceTargets(right_state);
            merged.reference_refresh = false;
            if (merged.initialization != .preserved) merged.initialization = .possible;
            if (right_state.initializedness != .initialized or right_state.requires_available_destination) {
                merged.setInitializationFacts(.fromLegacy(.maybe_initialized));
            } else {
                merged.value = try self.joinStorageAlternatives(
                    self.postStateValueType(right_state.target),
                    right_state.value,
                    try self.inputPlaceValueEffect(right_state.target),
                );
            }
            self.joinOpaqueOwnershipEffect(
                &merged,
                .{ .target = right_state.target, .initializedness = .initialized },
                right_state,
            );
            try joined.append(merged);
        }

        destination.clearRetainingCapacity();
        try destination.appendSlice(joined.items);
    }

    fn appendPostStatePartition(self: *Infer, partitions: *std.array_list.Managed(InputPostStateFlow), flow: *const InputPostStateFlow) anyerror!void {
        if (!flow.reachable) return;
        if (flow.alternatives.items.len != 0) {
            for (flow.alternatives.items) |*branch| try self.appendPostStatePartition(partitions, branch);
            return;
        }
        for (partitions.items) |*existing| if (existing.outcome == flow.outcome) {
            try self.joinInputPostStateCommon(existing, existing, flow);
            return;
        };
        std.debug.assert(partitions.items.len < 3);
        var retained = try flow.clone(self.allocator);
        partitions.append(retained) catch |err| {
            retained.deinit();
            return err;
        };
    }

    fn joinInputPostStateFallthrough(self: *Infer, destination: *InputPostStateFlow, left: *const InputPostStateFlow, right: *const InputPostStateFlow) anyerror!void {
        var joined = InputPostStateFlow.init(self.allocator);
        defer joined.deinit();
        if (self.selected_outcome != null and !self.addressed_outputs.contains(self.selected_outcome.?.binding)) {
            try self.appendPostStatePartition(&joined.alternatives, left);
            try self.appendPostStatePartition(&joined.alternatives, right);
            if (joined.alternatives.items.len == 1) {
                var only = joined.alternatives.pop().?;
                std.mem.swap(InputPostStateFlow, &joined, &only);
                only.deinit();
            } else {
                joined.reachable = joined.alternatives.items.len != 0;
                for (joined.alternatives.items, 0..) |*branch, index| {
                    if (index == 0) try joined.states.appendSlice(branch.states.items) else try self.joinInputPostStates(&joined.states, &joined.states, &branch.states);
                    for (branch.domains.items) |domain| try appendDomain(&joined.domains, domain);
                }
            }
        } else {
            try self.joinInputPostStateCommon(&joined, left, right);
        }
        std.mem.swap(InputPostStateFlow, destination, &joined);
    }

    fn joinInputPostStateCommon(
        self: *Infer,
        destination: *InputPostStateFlow,
        left: *const InputPostStateFlow,
        right: *const InputPostStateFlow,
    ) !void {
        if (!left.reachable and !right.reachable) {
            destination.states.clearRetainingCapacity();
            destination.reachable = false;
        } else if (!left.reachable) {
            try self.copyInputPostStateFlow(destination, right);
        } else if (!right.reachable) {
            try self.copyInputPostStateFlow(destination, left);
        } else {
            try self.joinInputPostStates(&destination.states, &left.states, &right.states);
            var domains = std.array_list.Managed(facts.InputDomain).init(self.allocator);
            defer domains.deinit();
            for (left.domains.items) |domain| try appendDomain(&domains, domain);
            for (right.domains.items) |domain| try appendDomain(&domains, domain);
            destination.domains.clearRetainingCapacity();
            try destination.domains.appendSlice(domains.items);
            destination.reachable = true;
            destination.outcome = if (left.outcome == right.outcome) left.outcome else .unknown;
        }
    }

    fn joinInputPostStateFlowBranch(
        self: *Infer,
        joined: *?InputPostStateFlow,
        branch: *const InputPostStateFlow,
    ) !void {
        if (joined.*) |*current| {
            var combined = InputPostStateFlow.init(self.allocator);
            try self.joinInputPostStateFallthrough(&combined, current, branch);
            current.deinit();
            current.* = combined;
        } else {
            const retained = try branch.clone(self.allocator);
            joined.* = retained;
        }
    }

    fn copyInputPostStateFlow(self: *Infer, destination: *InputPostStateFlow, source: *const InputPostStateFlow) !void {
        if (destination == source) return;
        var retained = try source.clone(self.allocator);
        std.mem.swap(InputPostStateFlow, destination, &retained);
        retained.deinit();
    }

    fn markAddressedOutput(self: *Infer, function: graph_mod.GlobalFunctionId, node: graph_mod.GlobalNodeId) anyerror!void {
        switch (self.graph.node(node).content) {
            .binding_use => |binding| if (self.outputIndex(function, binding) != null) {
                try self.addressed_outputs.put(binding, {});
            },
            .struct_field_access => |access| try self.markAddressedOutput(function, access.value),
            .choice_payload_access => |access| try self.markAddressedOutput(function, access.value),
            else => {},
        }
    }

    fn recordOutcomeExit(self: *Infer, exits: *?std.array_list.Managed(facts.PlacePostState), flow: *const InputPostStateFlow) anyerror!void {
        if (!flow.reachable) return;
        if (flow.alternatives.items.len != 0) {
            for (flow.alternatives.items) |*branch| try self.recordOutcomeExit(exits, branch);
            return;
        }
        if (self.selected_outcome) |selected| {
            if (!self.addressed_outputs.contains(selected.binding) and flow.outcome == .other) return;
        }
        for (flow.domains.items) |domain| try appendDomain(&self.domain_invalidations, domain);
        try self.recordInputPostStateExit(exits, &flow.states);
    }

    fn recordInputPostStateExit(
        self: *Infer,
        exits: *?std.array_list.Managed(facts.PlacePostState),
        states: *const std.array_list.Managed(facts.PlacePostState),
    ) !void {
        if (exits.*) |*current| {
            var combined = std.array_list.Managed(facts.PlacePostState).init(self.allocator);
            defer combined.deinit();
            try self.joinInputPostStates(&combined, current, states);
            current.clearRetainingCapacity();
            try current.appendSlice(combined.items);
        } else {
            exits.* = try self.cloneInputPostStates(states);
        }
    }

    fn cloneInputPostStates(
        self: *Infer,
        source: *const std.array_list.Managed(facts.PlacePostState),
    ) !std.array_list.Managed(facts.PlacePostState) {
        var result = std.array_list.Managed(facts.PlacePostState).init(self.allocator);
        try result.appendSlice(source.items);
        return result;
    }

    fn findInputPostState(
        self: *Infer,
        states: []const facts.PlacePostState,
        target: facts.InputPath,
    ) ?facts.PlacePostState {
        for (states) |state| if (self.inputPathEqual(state.target, target)) return state;
        return null;
    }

    fn inputPathEqual(_: *Infer, left: facts.InputPath, right: facts.InputPath) bool {
        return left.eql(right);
    }

    fn optionalInputPathEqual(self: *Infer, left: ?facts.InputPath, right: ?facts.InputPath) bool {
        if ((left == null) != (right == null)) return false;
        return if (left) |path| self.inputPathEqual(path, right.?) else true;
    }

    fn joinOpaqueOwnershipEffect(
        self: *Infer,
        merged: *facts.PlacePostState,
        left: facts.PlacePostState,
        right: facts.PlacePostState,
    ) void {
        const left_ownership = left.opaque_ownership;
        const right_ownership = right.opaque_ownership;
        if (left_ownership == .ambiguous or right_ownership == .ambiguous) {
            merged.opaque_ownership = .ambiguous;
            merged.opaque_storage = null;
            return;
        }
        if (left_ownership == .none and right_ownership == .none) {
            merged.opaque_ownership = .none;
            merged.opaque_storage = null;
            return;
        }

        const left_storage = if (left_ownership == .none) right.opaque_storage else left.opaque_storage;
        const right_storage = if (right_ownership == .none) left.opaque_storage else right.opaque_storage;
        if (!self.optionalInputPathEqual(left_storage, right_storage)) {
            merged.opaque_ownership = .ambiguous;
            merged.opaque_storage = null;
            return;
        }

        merged.opaque_storage = left_storage;
        if (left_ownership == .none or right_ownership == .none or
            left_ownership == .conditional or right_ownership == .conditional)
        {
            merged.opaque_ownership = .conditional;
        } else {
            merged.opaque_ownership = .definite;
        }
    }

    fn inputPlaceValueEffect(self: *Infer, target: facts.InputPath) !facts.ValueEffect {
        return .{ .input_place_values = try self.oneInputPath(target.input_index, target.projections) };
    }

    fn inferOpaqueStorageEffects(
        self: *Infer,
        function_id: graph_mod.GlobalFunctionId,
        block_id: graph_mod.GlobalBlockId,
        effects: *std.array_list.Managed(facts.OpaqueStorageEffect),
    ) ![]const facts.InputPath {
        var state = OpaqueEmptyState.init(self.allocator);
        defer state.deinit();
        var exits: ?std.array_list.Managed(facts.InputPath) = null;
        defer if (exits) |*emptied| emptied.deinit();
        try self.inferOpaqueEmptyBlock(function_id, block_id, effects, &state, &exits);
        if (state.reachable) try self.recordOpaqueEmptyExit(&exits, &state);

        const emptied = if (exits) |*items|
            try self.allocator.dupe(facts.InputPath, items.items)
        else
            &.{};
        for (emptied) |storage| self.removeOpaqueStorageEffects(effects, storage);
        return emptied;
    }

    fn inferOpaqueEmptyBlock(
        self: *Infer,
        function_id: graph_mod.GlobalFunctionId,
        block_id: graph_mod.GlobalBlockId,
        effects: *std.array_list.Managed(facts.OpaqueStorageEffect),
        state: *OpaqueEmptyState,
        exits: *?std.array_list.Managed(facts.InputPath),
    ) anyerror!void {
        const block = self.graph.blocks.items[@intFromEnum(block_id)];
        for (self.graph.node_refs.items[block.nodes.start..][0..block.nodes.len]) |node_id| {
            if (!state.reachable) break;
            try self.inferOpaqueEmptyNode(function_id, node_id, effects, state, exits);
        }
        if (state.reachable) if (block.ret_val) |value| {
            const nodes = self.graph.node_refs.items[block.nodes.start..][0..block.nodes.len];
            if (std.mem.indexOfScalar(graph_mod.GlobalNodeId, nodes, value) == null)
                try self.inferOpaqueEmptyExpression(function_id, value, effects, state, exits);
        };
    }

    fn inferOpaqueEmptyNode(
        self: *Infer,
        function_id: graph_mod.GlobalFunctionId,
        node_id: graph_mod.GlobalNodeId,
        effects: *std.array_list.Managed(facts.OpaqueStorageEffect),
        state: *OpaqueEmptyState,
        exits: *?std.array_list.Managed(facts.InputPath),
    ) anyerror!void {
        const node = self.graph.node(node_id);
        switch (node.content) {
            .binding_declaration => |binding| {
                const record = self.graph.binding(binding);
                if (!record.deferred_initialization) if (record.initialization) |initialization|
                    try self.inferOpaqueEmptyExpression(function_id, initialization, effects, state, exits);
            },
            .assignment => |assignment| {
                try self.inferOpaqueEmptyExpression(function_id, assignment.value, effects, state, exits);
                if (self.selected_outcome) |selected| if (assignment.binding == selected.binding) {
                    const known = try self.knownOutcome(try self.inferExpression(function_id, assignment.value), selected.parent_variants);
                    state.outcome_parent_mismatch = known.mismatch;
                    const origin = try self.expressionForwardOrigin(assignment.value);
                    const selected_origin = if (self.selected_forward) |forwarded| if (origin) |actual| actual.call == forwarded.call and actual.output_index == forwarded.selector.output_index else false else false;
                    state.outcome_variant = if (selected_origin and self.selected_forward_applied and !known.mismatch) selected.variant_index else known.variant;
                };
            },
            .function_call, .virtual_call => try self.inferOpaqueEmptyExpression(function_id, node_id, effects, state, exits),
            .if_statement => |statement| {
                try self.inferOpaqueEmptyExpression(function_id, statement.condition, effects, state, exits);
                var then_state = try state.clone(self.allocator);
                defer then_state.deinit();
                try self.inferOpaqueEmptyBlock(function_id, statement.then_block, effects, &then_state, exits);
                var else_state = try state.clone(self.allocator);
                defer else_state.deinit();
                if (statement.else_block) |child|
                    try self.inferOpaqueEmptyBlock(function_id, child, effects, &else_state, exits);
                try self.joinOpaqueEmptyFallthrough(state, &then_state, &else_state);
            },
            .while_statement => |statement| {
                try self.inferOpaqueEmptyExpression(function_id, statement.condition, effects, state, exits);
                var body_state = try state.clone(self.allocator);
                defer body_state.deinit();
                try self.inferOpaqueEmptyBlock(function_id, statement.body, effects, &body_state, exits);
                if (!self.inferring_completions) state.emptied.clearRetainingCapacity();
                state.outcome_variant = null;
                state.outcome_parent_mismatch = false;
            },
            .for_statement => |statement| {
                if (statement.init) |initialization|
                    try self.inferOpaqueEmptyNode(function_id, initialization, effects, state, exits);
                if (!state.reachable) return;
                try self.inferOpaqueEmptyExpression(function_id, statement.condition, effects, state, exits);
                var body_state = try state.clone(self.allocator);
                defer body_state.deinit();
                try self.inferOpaqueEmptyBlock(function_id, statement.body, effects, &body_state, exits);
                if (body_state.reachable) if (statement.increment) |increment|
                    try self.inferOpaqueEmptyNode(function_id, increment, effects, &body_state, exits);
                if (!self.inferring_completions) state.emptied.clearRetainingCapacity();
                state.outcome_variant = null;
                state.outcome_parent_mismatch = false;
            },
            .switch_statement => |switch_id| {
                const statement = self.graph.switches.items[@intFromEnum(switch_id)];
                try self.inferOpaqueEmptyExpression(function_id, statement.expression, effects, state, exits);
                var joined: ?OpaqueEmptyState = null;
                defer if (joined) |*joined_state| joined_state.deinit();
                for (self.graph.switch_cases.items[statement.cases.start..][0..statement.cases.len]) |case| {
                    var branch = try state.clone(self.allocator);
                    defer branch.deinit();
                    try self.inferOpaqueEmptyBlock(function_id, case.body, effects, &branch, exits);
                    try self.joinOpaqueEmptyBranch(&joined, &branch);
                }
                if (statement.default_block) |child| {
                    var branch = try state.clone(self.allocator);
                    defer branch.deinit();
                    try self.inferOpaqueEmptyBlock(function_id, child, effects, &branch, exits);
                    try self.joinOpaqueEmptyBranch(&joined, &branch);
                } else if (!statement.exhaustive) {
                    try self.joinOpaqueEmptyBranch(&joined, state);
                }
                if (joined) |*joined_state|
                    try self.copyOpaqueEmptyState(state, joined_state)
                else
                    state.reachable = false;
            },
            .return_statement => |statement| {
                if (statement.expression) |expression|
                    try self.inferOpaqueEmptyExpression(function_id, expression, effects, state, exits);
                try self.inferOpaqueEmptyRange(function_id, statement.cleanup, effects, state, exits);
                if (state.reachable) try self.recordOpaqueEmptyExit(exits, state);
                state.reachable = false;
            },
            .struct_field_store => |store| {
                try self.inferOpaqueEmptyExpression(function_id, store.struct_ptr, effects, state, exits);
                try self.inferOpaqueEmptyExpression(function_id, store.value, effects, state, exits);
                if (!self.inferring_completions) {
                    state.emptied.clearRetainingCapacity();
                    state.outcome_variant = null;
                    state.outcome_parent_mismatch = false;
                }
            },
            .array_store => |store| {
                try self.inferOpaqueEmptyExpression(function_id, store.array_ptr, effects, state, exits);
                try self.inferOpaqueEmptyExpression(function_id, store.index, effects, state, exits);
                try self.inferOpaqueEmptyExpression(function_id, store.value, effects, state, exits);
                if (!self.inferring_completions) {
                    state.emptied.clearRetainingCapacity();
                    state.outcome_variant = null;
                    state.outcome_parent_mismatch = false;
                }
            },
            .pointer_assignment => |assignment| {
                try self.inferOpaqueEmptyExpression(function_id, assignment.pointer, effects, state, exits);
                try self.inferOpaqueEmptyExpression(function_id, assignment.value, effects, state, exits);
                if (!self.inferring_completions) {
                    state.emptied.clearRetainingCapacity();
                    state.outcome_variant = null;
                    state.outcome_parent_mismatch = false;
                }
            },
            .code_block, .value_sequence, .replacement => |child| try self.inferOpaqueEmptyBlock(function_id, child, effects, state, exits),
            .break_statement, .continue_statement, .abort_statement => state.reachable = false,
            .auto_deinit_binding => |auto_id| try self.applyAutoDeinitOpaqueEffects(function_id, auto_id, effects, state),
            else => try self.inferOpaqueEmptyExpression(function_id, node_id, effects, state, exits),
        }
    }

    fn inferOpaqueEmptyRange(
        self: *Infer,
        function_id: graph_mod.GlobalFunctionId,
        range: graph_mod.NodeRange,
        effects: *std.array_list.Managed(facts.OpaqueStorageEffect),
        state: *OpaqueEmptyState,
        exits: *?std.array_list.Managed(facts.InputPath),
    ) anyerror!void {
        for (self.graph.node_refs.items[range.start..][0..range.len]) |node_id| {
            if (!state.reachable) break;
            try self.inferOpaqueEmptyNode(function_id, node_id, effects, state, exits);
        }
    }

    fn applyAutoDeinitOpaqueEffects(
        self: *Infer,
        function_id: graph_mod.GlobalFunctionId,
        auto_id: graph_mod.GlobalAutoDeinitId,
        effects: *std.array_list.Managed(facts.OpaqueStorageEffect),
        state: *OpaqueEmptyState,
    ) !void {
        if (self.cleanup) |active| if (!active.roots.contains(auto_id)) return;
        const cleanup = self.graph.auto_deinits.items[@intFromEnum(auto_id)];
        const binding_effect = if (cleanup.targetNode()) |target|
            try self.inferExpression(function_id, target)
        else if (self.bindings.get(cleanup.ownerBinding().?)) |stored|
            stored.*
        else if (self.inputIndex(function_id, cleanup.ownerBinding().?)) |index|
            try self.inputValueEffect(index, &.{})
        else
            null;
        try self.applyCleanupOpaqueEffects(function_id, cleanup.deinit_fn, cleanup.input, cleanup.self_field_index, cleanup.fields, binding_effect, effects, state);
    }

    fn applyCleanupOpaqueEffects(self: *Infer, function_id: graph_mod.GlobalFunctionId, callee: ?graph_mod.GlobalFunctionId, input_node: ?graph_mod.GlobalNodeId, self_index: u32, fields: primitives.Range(graph_mod.GlobalAutoDeinitFieldId), receiver: ?facts.ValueEffect, effects: *std.array_list.Managed(facts.OpaqueStorageEffect), state: *OpaqueEmptyState) anyerror!void {
        const alternative = callee != null and fields.len != 0;
        var whole = if (alternative) try state.clone(self.allocator) else OpaqueEmptyState.init(self.allocator);
        defer whole.deinit();
        const selected = if (alternative) &whole else state;
        if (callee) |deinit_fn| if (input_node) |input| {
            if (self.engine.summaryFor(deinit_fn)) |summary|
                try self.applyOpaqueEmptySummary(
                    function_id,
                    summary,
                    input,
                    effects,
                    selected,
                    if (receiver) |effect| .{ .input_index = self_index, .effect = effect } else null,
                );
        };
        if (receiver) |effect|
            try self.applyAutoDeinitFieldOpaqueEffects(function_id, fields, effects, state, effect);
        if (alternative) try self.joinOpaqueEmptyFallthrough(state, &whole, state);
    }

    fn applyAutoDeinitFieldOpaqueEffects(
        self: *Infer,
        function_id: graph_mod.GlobalFunctionId,
        field_range: primitives.Range(graph_mod.GlobalAutoDeinitFieldId),
        effects: *std.array_list.Managed(facts.OpaqueStorageEffect),
        state: *OpaqueEmptyState,
        parent_effect: facts.ValueEffect,
    ) !void {
        for (self.graph.auto_deinit_fields.items[field_range.start..][0..field_range.len], 0..) |field, index| {
            if (self.cleanup) |active| if (!active.fields.contains(@enumFromInt(field_range.start + @as(u32, @intCast(index))))) continue;
            if (field.is_variant) if (parent_effect.known_choice_variant) |active| {
                if (active != field.field_index) continue;
            };
            if (field.repeat_count == 0) continue;
            const field_effect = try self.projectValueEffect(parent_effect, if (field.repeat_count != null)
                .dynamic_index
            else if (field.is_variant)
                .{ .variant = field.field_index }
            else
                .{ .field = field.field_index });
            try self.applyCleanupOpaqueEffects(function_id, field.deinit_fn, field.input, field.self_field_index, field.fields, field_effect, effects, state);
        }
    }

    fn inferOpaqueEmptyExpression(
        self: *Infer,
        function_id: graph_mod.GlobalFunctionId,
        node_id: graph_mod.GlobalNodeId,
        effects: *std.array_list.Managed(facts.OpaqueStorageEffect),
        state: *OpaqueEmptyState,
        exits: *?std.array_list.Managed(facts.InputPath),
    ) anyerror!void {
        const node = self.graph.node(node_id);
        switch (node.content) {
            .value_sequence, .replacement => |block| try self.inferOpaqueEmptyBlock(function_id, block, effects, state, exits),
            .move_value, .denied_implicit_copy, .address_of => |value| try self.inferOpaqueEmptyExpression(function_id, value, effects, state, exits),
            .dereference => |value| try self.inferOpaqueEmptyExpression(function_id, value.pointer, effects, state, exits),
            .struct_value_literal => |literal| {
                for (self.graph.value_fields.items[literal.fields.start..][0..literal.fields.len]) |field|
                    try self.inferOpaqueEmptyExpression(function_id, field.value, effects, state, exits);
            },
            .list_literal => |literal| {
                for (self.graph.node_refs.items[literal.elements.start..][0..literal.elements.len]) |element|
                    try self.inferOpaqueEmptyExpression(function_id, element, effects, state, exits);
            },
            .array_literal => |literal| {
                for (self.graph.node_refs.items[literal.elements.start..][0..literal.elements.len]) |element|
                    try self.inferOpaqueEmptyExpression(function_id, element, effects, state, exits);
            },
            .choice_literal => |literal| {
                if (literal.payload) |payload|
                    try self.inferOpaqueEmptyExpression(function_id, payload, effects, state, exits);
            },
            .struct_field_access => |access| try self.inferOpaqueEmptyExpression(function_id, access.value, effects, state, exits),
            .choice_payload_access => |access| try self.inferOpaqueEmptyExpression(function_id, access.value, effects, state, exits),
            .array_index => |index| {
                try self.inferOpaqueEmptyExpression(function_id, index.array_ptr, effects, state, exits);
                try self.inferOpaqueEmptyExpression(function_id, index.index, effects, state, exits);
            },
            .explicit_cast => |cast| try self.inferOpaqueEmptyExpression(function_id, cast.value, effects, state, exits),
            .binary_operation => |operation| {
                try self.inferOpaqueEmptyExpression(function_id, operation.left, effects, state, exits);
                try self.inferOpaqueEmptyExpression(function_id, operation.right, effects, state, exits);
            },
            .comparison => |comparison| {
                try self.inferOpaqueEmptyExpression(function_id, comparison.left, effects, state, exits);
                try self.inferOpaqueEmptyExpression(function_id, comparison.right, effects, state, exits);
            },
            .logical_operation => |operation| {
                try self.inferOpaqueEmptyExpression(function_id, operation.left, effects, state, exits);
                try self.inferConditionalOpaqueEmptyExpression(function_id, operation.right, effects, state, exits);
            },
            .nullable_unwrap_or => |unwrap_id| {
                const unwrap = self.graph.nullable_unwraps.items[@intFromEnum(unwrap_id)];
                try self.inferOpaqueEmptyExpression(function_id, unwrap.nullable_value, effects, state, exits);
                try self.inferConditionalOpaqueEmptyExpression(function_id, unwrap.fallback_value, effects, state, exits);
            },
            .error_propagation => |propagation_id| {
                const propagation = self.graph.error_propagations.items[@intFromEnum(propagation_id)];
                try self.inferOpaqueEmptyExpression(function_id, propagation.errable_value, effects, state, exits);
                var error_state = try state.clone(self.allocator);
                defer error_state.deinit();
                error_state.outcome_variant = null;
                error_state.outcome_parent_mismatch = false;
                try self.inferOpaqueEmptyRange(function_id, propagation.cleanup_nodes, effects, &error_state, exits);
                if (error_state.reachable) try self.recordOpaqueEmptyExit(exits, &error_state);
            },
            .function_call => |call| {
                if (call.callee_value) |value| try self.inferOpaqueEmptyExpression(function_id, value, effects, state, exits);
                try self.inferOpaqueEmptyExpression(function_id, call.input, effects, state, exits);
                const previous_forwarded = self.forwarded_outcome;
                self.forwarded_outcome = if (self.selected_forward) |origin| if (origin.call == node_id) origin.selector else null else null;
                defer self.forwarded_outcome = previous_forwarded;
                try self.applyOpaqueEmptyFunctionCall(function_id, call.callee, call.input, effects, state);
                if (self.inferring_completions) if (self.engine.summaryFor(call.callee)) |summary|
                    try self.applyReturningEntryCompletions(function_id, summary, call.input, effects, state);
            },
            .virtual_call => |virtual_call_id| {
                const call = self.graph.virtual_calls.items[@intFromEnum(virtual_call_id)];
                try self.inferOpaqueEmptyExpression(function_id, call.handle, effects, state, exits);
                try self.inferOpaqueEmptyExpression(function_id, call.input, effects, state, exits);
                const previous_forwarded = self.forwarded_outcome;
                self.forwarded_outcome = if (self.selected_forward) |origin| if (origin.call == node_id) origin.selector else null else null;
                defer self.forwarded_outcome = previous_forwarded;
                if (try self.virtualSummary(call.safety_methods)) |summary|
                    try self.applyOpaqueEmptySummary(function_id, summary, call.input, effects, state, null);
            },
            .virtualize => |virtualize_id| try self.inferOpaqueEmptyExpression(
                function_id,
                self.graph.virtualizes.items[@intFromEnum(virtualize_id)].value,
                effects,
                state,
                exits,
            ),

            else => {},
        }
    }

    fn inferConditionalOpaqueEmptyExpression(
        self: *Infer,
        function_id: graph_mod.GlobalFunctionId,
        node_id: graph_mod.GlobalNodeId,
        effects: *std.array_list.Managed(facts.OpaqueStorageEffect),
        state: *OpaqueEmptyState,
        exits: *?std.array_list.Managed(facts.InputPath),
    ) !void {
        var executed = try state.clone(self.allocator);
        defer executed.deinit();
        try self.inferOpaqueEmptyExpression(function_id, node_id, effects, &executed, exits);
        var skipped = try state.clone(self.allocator);
        defer skipped.deinit();
        try self.joinOpaqueEmptyFallthrough(state, &executed, &skipped);
    }

    // Complete guard coverage proves that every normal return selected each
    // common entry condition. Apply only the matching earlier call's definite
    // completions; its argument expressions have already been evaluated.
    fn applyReturningEntryCompletions(self: *Infer, function_id: graph_mod.GlobalFunctionId, callee: facts.SafetySummary, input: graph_mod.GlobalNodeId, effects: *std.array_list.Managed(facts.OpaqueStorageEffect), state: *OpaqueEmptyState) anyerror!void {
        if (!callee.guarded_returns_complete) return;
        const args = self.structArguments(input) orelse return;
        var first: ?facts.ChoiceConditions = null;
        for (callee.guarded_effects) |guard| if (!guard.conditions.impossible) {
            first = guard.conditions;
            break;
        };
        const initial = first orelse return;
        for (initial.terms) |term| {
            if (term.subject != .entry_input or term.index >= args.len) continue;
            var common = true;
            for (callee.guarded_effects) |guard| {
                if (guard.conditions.impossible) continue;
                var present = false;
                for (guard.conditions.terms) |other| if (term.eql(other)) {
                    present = true;
                    break;
                };
                if (!present) {
                    common = false;
                    break;
                }
            }
            if (!common) continue;
            const origin = try self.expressionForwardOrigin(args[term.index].value) orelse continue;
            const output_index = origin.output_index orelse continue;
            var parents = std.array_list.Managed(u32).init(self.allocator);
            defer parents.deinit();
            try parents.appendSlice(origin.parent_variants);
            var supported = true;
            for (term.projections) |projection| switch (projection) {
                .variant => |variant| try parents.append(variant),
                else => {
                    supported = false;
                    break;
                },
            };
            if (!supported) continue;
            const origin_node = self.graph.node(origin.call);
            const source_summary: ?facts.SafetySummary = switch (origin_node.content) {
                .function_call => |call| self.engine.summaryFor(call.callee),
                .virtual_call => |id| try self.virtualSummary(self.graph.virtual_calls.items[@intFromEnum(id)].safety_methods),
                else => null,
            };
            const summary = source_summary orelse continue;
            const source_input = switch (origin_node.content) {
                .function_call => |call| call.input,
                .virtual_call => |id| self.graph.virtual_calls.items[@intFromEnum(id)].input,
                else => continue,
            };
            const source_args = self.structArguments(source_input) orelse continue;
            for (summary.outcome_post_states) |outcome| {
                if (!outcome.reachable or outcome.output_index != output_index or outcome.variant_index != term.variant_index or !std.mem.eql(u32, outcome.parent_variants, parents.items)) continue;
                const selected = try self.selectForwardedEffects(summary, outcome);
                try self.applyOpaqueEmptySummaryArguments(function_id, selected, source_args, effects, state, null);
                break;
            }
        }
    }

    fn applyOpaqueEmptyFunctionCall(
        self: *Infer,
        function_id: graph_mod.GlobalFunctionId,
        callee: graph_mod.GlobalFunctionId,
        input: graph_mod.GlobalNodeId,
        effects: *std.array_list.Managed(facts.OpaqueStorageEffect),
        state: *OpaqueEmptyState,
    ) !void {
        const arguments = self.structArguments(input) orelse return;
        const callee_function = self.graph.function(callee);
        if (self.inferring_completions) {
            if (callee_function.safety_primitive == .execution_complete) {
                if (arguments.len == 0) return;
                try self.recordOpaqueStorageEmpties(state, try self.inferInputPaths(function_id, arguments[0].value));
                return;
            }
            if (callee_function.safety_primitive != .none) return;
            const summary = self.engine.summaryFor(callee) orelse return;
            try self.applyOpaqueEmptySummary(function_id, summary, input, effects, state, null);
            return;
        }
        switch (primitive_transfer.forPrimitive(callee_function.safety_primitive).opaque_state) {
            .clear_empty => {
                state.emptied.clearRetainingCapacity();
                return;
            },
            .store_hidden => {
                if (arguments.len != 3) return;
                const storages = try self.inferInputPaths(function_id, arguments[0].value);
                const hidden = try self.inferExpression(function_id, arguments[2].value);
                try self.recordOpaqueStorageWrites(effects, state, storages, hidden);
                return;
            },
            .relocate_hidden => {
                if (arguments.len != 2) return;
                const sources = try self.inferInputPaths(function_id, arguments[0].value);
                if (sources.len == 0) return;
                if (self.opaque_relocation_sink) |sink| for (sources) |path| try appendInputPath(sink, path);
                const destinations = try self.inferInputPaths(function_id, arguments[1].value);
                try self.recordOpaqueRelocation(effects, state, sources, destinations);
                return;
            },
            .mark_empty => {
                if (arguments.len != 1) return;
                const storages = try self.inferInputPaths(function_id, arguments[0].value);
                try self.recordOpaqueStorageEmpties(state, storages);
                return;
            },
            .none => {},
        }
        const summary = self.engine.summaryFor(callee) orelse return;
        try self.applyOpaqueEmptySummary(function_id, summary, input, effects, state, null);
    }

    fn applyOpaqueEmptySummary(
        self: *Infer,
        function_id: graph_mod.GlobalFunctionId,
        summary: facts.SafetySummary,
        input: graph_mod.GlobalNodeId,
        effects: *std.array_list.Managed(facts.OpaqueStorageEffect),
        state: *OpaqueEmptyState,
        override: ?SymbolicInputOverride,
    ) !void {
        const arguments = self.structArguments(input) orelse return;
        var selected = summary;
        if (self.forwarded_outcome) |selector| for (summary.outcome_post_states) |outcome| {
            if (outcome.output_index == selector.output_index and outcome.variant_index == selector.variant_index and std.mem.eql(u32, outcome.parent_variants, selector.parent_variants)) {
                selected = try self.selectForwardedEffects(summary, outcome);
                self.selected_forward_applied = true;
                break;
            }
        };
        try self.applyOpaqueEmptySummaryArguments(function_id, selected, arguments, effects, state, override);
    }

    fn applyOpaqueEmptySummaryArguments(
        self: *Infer,
        function_id: graph_mod.GlobalFunctionId,
        summary: facts.SafetySummary,
        arguments: []const graph_mod.ValueField,
        effects: *std.array_list.Managed(facts.OpaqueStorageEffect),
        state: *OpaqueEmptyState,
        override: ?SymbolicInputOverride,
    ) !void {
        if (self.inferring_completions) {
            for (summary.outcome_post_states) |outcome| if (outcome.completed_executions.len != 0) {
                self.opaque_empty_seen = true;
                break;
            };
            for (summary.completed_executions) |completed| {
                if (completed.input_index >= arguments.len) continue;
                if (override) |receiver| if (receiver.input_index == completed.input_index) {
                    var value = receiver.effect;
                    for (completed.projections) |projection| value = try self.projectValueEffect(value, projection);
                    // Cleanup of a by-value receipt field completes its carried
                    // identities, not the lifetime of the temporary self slot.
                    try self.recordOpaqueStorageEmpties(state, value.input_execution_receipts);
                    continue;
                };
                const paths = try self.substituteRequiredInputPath(function_id, completed, arguments, override);
                try self.recordOpaqueStorageEmpties(state, paths);
            }
            return;
        }
        if (self.opaque_relocation_sink) |sink| for (summary.opaque_relocation_sources) |path| {
            const sources = try self.substituteRequiredInputPath(function_id, path, arguments, override);
            for (sources) |mapped| try appendInputPath(sink, mapped);
        };
        if (self.summaryMayRepopulateOpaqueStorage(summary)) state.emptied.clearRetainingCapacity();
        for (summary.outcome_post_states) |outcome| if (outcome.opaque_storage_empties.len != 0) {
            self.opaque_empty_seen = true;
            break;
        };
        for (summary.opaque_storage_effects) |effect| {
            if (effect.storage.input_index >= arguments.len) continue;
            const storages = try self.substituteRequiredInputPath(function_id, effect.storage, arguments, override);
            const hidden = try self.substituteOutputWithOverride(function_id, effect.hidden_dependencies, arguments, override);
            try self.recordOpaqueStorageWrites(effects, state, storages, hidden);
        }
        for (summary.opaque_storage_empties) |empty| {
            if (empty.input_index >= arguments.len) continue;
            const storages = try self.substituteRequiredInputPath(function_id, empty, arguments, override);
            try self.recordOpaqueStorageEmpties(state, storages);
        }
    }

    fn recordOpaqueRelocation(
        self: *Infer,
        effects: *std.array_list.Managed(facts.OpaqueStorageEffect),
        state: *OpaqueEmptyState,
        sources: []const facts.InputPath,
        destinations: []const facts.InputPath,
    ) !void {
        var hidden: facts.ValueEffect = .{ .opaque_storage_dependencies = sources };
        // Preserve dependencies introduced before this relocation in the
        // same body, as well as the caller's entry contents.
        for (effects.items) |previous| {
            for (sources) |path| {
                if (!self.inputPathEqual(previous.storage, path)) continue;
                hidden = try self.mergeValueEffects(hidden, previous.hidden_dependencies);
                break;
            }
        }
        try self.recordOpaqueStorageWrites(effects, state, destinations, hidden);
    }

    fn recordOpaqueStorageWrites(
        self: *Infer,
        effects: *std.array_list.Managed(facts.OpaqueStorageEffect),
        state: *OpaqueEmptyState,
        storages: []const facts.InputPath,
        hidden: facts.ValueEffect,
    ) !void {
        if (storages.len == 0) self.unbound_opaque_dependencies = try self.mergeValueEffects(self.unbound_opaque_dependencies, try self.flattenHiddenDependencies(hidden));
        for (storages) |storage| {
            self.removeOpaqueStorageRelease(&state.emptied, storage);
            try self.recordOpaqueStorageEffect(effects, storage, hidden);
        }
    }

    fn effectOwnsValue(effect: facts.ValueEffect) bool {
        if (effect.fresh_cleanup_obligation or effect.fresh_owned_roots.len != 0) return true;
        for (effect.input_dependencies) |dependency| if (dependency.transfers_ownership) return true;
        for (effect.fields) |field| if (effectOwnsValue(field.value.*)) return true;
        for (effect.variants) |variant| if (effectOwnsValue(variant.value.*)) return true;
        return false;
    }

    fn flattenHiddenDependencies(self: *Infer, effect: facts.ValueEffect) anyerror!facts.ValueEffect {
        const dependencies = try self.dependencyOnlyEffect(effect);
        var result = try self.validityOnlyEffect(dependencies);
        result.fields = &.{};
        result.variants = &.{};
        for (dependencies.fields) |field| result = try self.mergeValueEffects(result, try self.flattenHiddenDependencies(field.value.*));
        for (dependencies.variants) |variant| result = try self.mergeValueEffects(result, try self.flattenHiddenDependencies(variant.value.*));
        return result;
    }

    fn recordOpaqueStorageEmpties(
        self: *Infer,
        state: *OpaqueEmptyState,
        storages: []const facts.InputPath,
    ) !void {
        if (storages.len != 0) self.opaque_empty_seen = true;
        for (storages) |storage| try self.recordOpaqueStorageRelease(&state.emptied, storage);
    }

    fn joinOpaqueEmptyFallthrough(
        self: *Infer,
        destination: *OpaqueEmptyState,
        left: *const OpaqueEmptyState,
        right: *const OpaqueEmptyState,
    ) !void {
        if (!left.reachable and !right.reachable) {
            destination.emptied.clearRetainingCapacity();
            destination.reachable = false;
            return;
        }
        if (!left.reachable) return self.copyOpaqueEmptyState(destination, right);
        if (!right.reachable) return self.copyOpaqueEmptyState(destination, left);
        const joined = try self.intersectInputPaths(left.emptied.items, right.emptied.items);
        destination.emptied.clearRetainingCapacity();
        try destination.emptied.appendSlice(joined);
        destination.outcome_variant = if (left.outcome_variant == right.outcome_variant) left.outcome_variant else null;
        destination.outcome_parent_mismatch = left.outcome_parent_mismatch and right.outcome_parent_mismatch;
        destination.reachable = true;
    }

    fn joinOpaqueEmptyBranch(
        self: *Infer,
        joined: *?OpaqueEmptyState,
        branch: *const OpaqueEmptyState,
    ) !void {
        if (joined.*) |*current| {
            var combined = OpaqueEmptyState.init(self.allocator);
            try self.joinOpaqueEmptyFallthrough(&combined, current, branch);
            current.deinit();
            current.* = combined;
        } else {
            joined.* = try branch.clone(self.allocator);
        }
    }

    fn copyOpaqueEmptyState(
        self: *Infer,
        destination: *OpaqueEmptyState,
        source: *const OpaqueEmptyState,
    ) !void {
        _ = self;
        destination.emptied.clearRetainingCapacity();
        try destination.emptied.appendSlice(source.emptied.items);
        destination.reachable = source.reachable;
        destination.outcome_variant = source.outcome_variant;
        destination.outcome_parent_mismatch = source.outcome_parent_mismatch;
    }

    fn recordOpaqueEmptyExit(
        self: *Infer,
        exits: *?std.array_list.Managed(facts.InputPath),
        state: *const OpaqueEmptyState,
    ) !void {
        if (self.selected_outcome) |selected| if (!self.addressed_outputs.contains(selected.binding)) {
            if (state.outcome_parent_mismatch) return;
            if (state.outcome_variant) |variant| if (variant != selected.variant_index) return;
        };
        const emptied = state.emptied.items;
        if (exits.*) |*current| {
            const joined = try self.intersectInputPaths(current.items, emptied);
            current.clearRetainingCapacity();
            try current.appendSlice(joined);
        } else {
            var first = std.array_list.Managed(facts.InputPath).init(self.allocator);
            try first.appendSlice(emptied);
            exits.* = first;
        }
    }

    fn removeOpaqueStorageRelease(
        self: *Infer,
        empties: *std.array_list.Managed(facts.InputPath),
        storage: facts.InputPath,
    ) void {
        var index: usize = 0;
        while (index < empties.items.len) {
            if (self.inputPathEqual(empties.items[index], storage)) {
                _ = empties.orderedRemove(index);
            } else {
                index += 1;
            }
        }
    }

    fn recordOpaqueStorageEffect(
        self: *Infer,
        effects: *std.array_list.Managed(facts.OpaqueStorageEffect),
        storage: facts.InputPath,
        hidden: facts.ValueEffect,
    ) !void {
        const dependencies_only = try self.dependencyOnlyEffect(hidden);
        for (effects.items) |*existing| {
            if (!self.inputPathEqual(existing.storage, storage)) continue;
            existing.hidden_dependencies = try self.mergeValueEffects(existing.hidden_dependencies, dependencies_only);
            return;
        }
        try effects.append(.{ .storage = storage, .hidden_dependencies = dependencies_only });
    }

    fn recordOpaqueStorageRelease(
        self: *Infer,
        empties: *std.array_list.Managed(facts.InputPath),
        storage: facts.InputPath,
    ) !void {
        _ = self;
        try appendInputPath(empties, storage);
    }

    fn removeOpaqueStorageEffects(
        self: *Infer,
        effects: *std.array_list.Managed(facts.OpaqueStorageEffect),
        storage: facts.InputPath,
    ) void {
        var index: usize = 0;
        while (index < effects.items.len) {
            if (self.inputPathEqual(effects.items[index].storage, storage)) {
                _ = effects.orderedRemove(index);
            } else {
                index += 1;
            }
        }
    }

    fn intersectInputPaths(
        self: *Infer,
        left: []const facts.InputPath,
        right: []const facts.InputPath,
    ) ![]const facts.InputPath {
        var result = std.array_list.Managed(facts.InputPath).init(self.allocator);
        for (left) |candidate| {
            for (right) |other| {
                if (!self.inputPathEqual(candidate, other)) continue;
                try appendInputPath(&result, candidate);
                break;
            }
        }
        return result.toOwnedSlice();
    }

    fn summaryMayRepopulateOpaqueStorage(self: *Infer, summary: facts.SafetySummary) bool {
        for (summary.input_post_states) |post_state| {
            if (post_state.opaque_ownership != .none or
                post_state.initializedness != .initialized or
                !post_state.may_repopulate_opaque_storage) continue;

            // A write-like effect on a projection is irrelevant when the
            // summary final state ends an ancestor place. This occurs when
            // destructor dispatch mutates a field before deinitializing self.
            var ended_by_ancestor = false;
            for (summary.input_post_states) |terminal| {
                if (terminal.initializedness != .deinitialized and
                    terminal.initializedness != .moved) continue;
                if (self.inputPathPrefix(terminal.target, post_state.target)) {
                    ended_by_ancestor = true;
                    break;
                }
            }
            if (!ended_by_ancestor) return true;
        }
        return false;
    }

    // Structural cleanup may be summarized even when a field moved into a
    // return value. Its receipt is still live, so it cannot establish a join.
    fn filterReturnedExecutionCompletions(self: *Infer, outputs: []const facts.ValueEffect, paths: []const facts.InputPath, selector: ?outcome_selectors.Selector) ![]const facts.InputPath {
        var result = std.array_list.Managed(facts.InputPath).init(self.allocator);
        for (paths) |path| {
            var carried = false;
            for (outputs, 0..) |output, index| {
                var selected = output;
                if (selector) |choice| if (choice.output_index == index) {
                    // Descend only through explicitly represented variant
                    // payloads. If a selector is unavailable retain the full
                    // envelope, which is conservative.
                    var found_all = true;
                    for (choice.parent_variants) |parent| {
                        var found = false;
                        for (selected.variants) |variant| if (variant.index == parent) {
                            selected = variant.value.*;
                            found = true;
                            break;
                        };
                        if (!found) {
                            found_all = false;
                            break;
                        }
                    }
                    if (found_all) {
                        var found = false;
                        for (selected.variants) |variant| if (variant.index == choice.variant_index) {
                            selected = variant.value.*;
                            found = true;
                            break;
                        };
                        if (!found) selected = output;
                    } else selected = output;
                };
                if (returnedExecutionOverlaps(selected, path)) {
                    carried = true;
                    break;
                }
            }
            if (!carried) try result.append(path);
        }
        return result.toOwnedSlice();
    }

    // A possible cleanup does not complete a receipt that may instead have
    // moved into opaque storage. Its finalization requires the storage's own
    // verified completion protocol, independently of lifetime dependencies.
    fn filterRetainedExecutionCompletions(self: *Infer, retained: []const facts.OpaqueStorageEffect, paths: []const facts.InputPath) ![]const facts.InputPath {
        var result = std.array_list.Managed(facts.InputPath).init(self.allocator);
        for (paths) |path| {
            var carried = false;
            for (retained) |effect| if (returnedExecutionOverlaps(effect.hidden_dependencies, path)) {
                carried = true;
                break;
            };
            if (!carried) try result.append(path);
        }
        return result.toOwnedSlice();
    }

    fn returnedExecutionOverlaps(effect: facts.ValueEffect, path: facts.InputPath) bool {
        for (effect.input_execution_receipts) |receipt| {
            if (receipt.input_index != path.input_index or receipt.storage_domain != path.storage_domain) continue;
            const shared = @min(receipt.projections.len, path.projections.len);
            var overlaps = true;
            for (receipt.projections[0..shared], path.projections[0..shared]) |a, b| {
                if (std.meta.eql(a, b) or a == .dynamic_index or b == .dynamic_index) continue;
                overlaps = false;
                break;
            }
            if (overlaps) return true;
        }
        for (effect.fields) |field| if (returnedExecutionOverlaps(field.value.*, path)) return true;
        for (effect.variants) |variant| if (returnedExecutionOverlaps(variant.value.*, path)) return true;
        return false;
    }

    fn inputPathPrefix(self: *Infer, prefix: facts.InputPath, path: facts.InputPath) bool {
        _ = self;
        if (prefix.input_index != path.input_index or prefix.storage_domain != path.storage_domain or prefix.projections.len > path.projections.len) return false;
        for (prefix.projections, path.projections[0..prefix.projections.len]) |left, right|
            if (!std.meta.eql(left, right)) return false;
        return true;
    }

    fn dependencyOnlyEffect(self: *Infer, effect: facts.ValueEffect) !facts.ValueEffect {
        var owned_sources = std.array_list.Managed(facts.FreshEffectSource).init(self.allocator);
        defer owned_sources.deinit();
        try self.collectFreshOwnedSources(effect, &owned_sources);
        return self.dependencyOnlyEffectExcludingOwned(effect, owned_sources.items);
    }

    fn collectFreshOwnedSources(
        self: *Infer,
        effect: facts.ValueEffect,
        sources: *std.array_list.Managed(facts.FreshEffectSource),
    ) !void {
        for (effect.fresh_owned_roots) |source| try appendFresh(sources, source);
        for (effect.fields) |field| try self.collectFreshOwnedSources(field.value.*, sources);
        for (effect.variants) |variant| try self.collectFreshOwnedSources(variant.value.*, sources);
    }

    fn dependencyOnlyEffectExcludingOwned(
        self: *Infer,
        effect: facts.ValueEffect,
        owned_sources: []const facts.FreshEffectSource,
    ) !facts.ValueEffect {
        const input_dependencies = try self.allocator.dupe(facts.InputDependency, effect.input_dependencies);
        for (input_dependencies) |*dependency| dependency.transfers_ownership = false;

        var fresh_dependencies = std.array_list.Managed(facts.FreshEffectSource).init(self.allocator);
        for (effect.fresh_dependencies) |source| {
            var owned = false;
            for (owned_sources) |owned_source| if (owned_source == source) {
                owned = true;
                break;
            };
            if (!owned) try appendFresh(&fresh_dependencies, source);
        }

        const fields = try self.allocator.alloc(facts.OutputFieldEffect, effect.fields.len);
        for (effect.fields, 0..) |field, index| {
            const value = try self.allocator.create(facts.ValueEffect);
            value.* = try self.dependencyOnlyEffectExcludingOwned(field.value.*, owned_sources);
            fields[index] = .{ .index = field.index, .value = value };
        }
        const variants = try self.allocator.alloc(facts.OutputVariantEffect, effect.variants.len);
        for (effect.variants, 0..) |variant, index| {
            const value = try self.allocator.create(facts.ValueEffect);
            value.* = try self.dependencyOnlyEffectExcludingOwned(variant.value.*, owned_sources);
            variants[index] = .{ .index = variant.index, .value = value };
        }
        return .{
            .input_dependencies = input_dependencies,
            // Erasing representation must not erase pending execution
            // obligations. The caller checks these before retaining a value
            // in an opaque domain that has no completion protocol yet.
            .input_execution_receipts = effect.input_execution_receipts,
            .fresh_executions = effect.fresh_executions,
            .input_places = effect.input_places,
            .input_generation_dependencies = effect.input_generation_dependencies,
            .input_captured_storages = effect.input_captured_storages,
            .input_receiver_values = effect.input_receiver_values,
            .input_place_values = effect.input_place_values,
            .input_owned_roots = effect.input_owned_roots,
            .opaque_generation_dependencies = effect.opaque_generation_dependencies,
            .opaque_storage_dependencies = effect.opaque_storage_dependencies,
            .fields = fields,
            .variants = variants,
            .fresh_dependencies = try fresh_dependencies.toOwnedSlice(),
        };
    }

    fn inferRequiredLiveInputsBlock(
        self: *Infer,
        function_id: graph_mod.GlobalFunctionId,
        block_id: graph_mod.GlobalBlockId,
        required: *std.array_list.Managed(facts.InputPath),
    ) anyerror!void {
        const block = self.graph.blocks.items[@intFromEnum(block_id)];
        for (self.graph.node_refs.items[block.nodes.start..][0..block.nodes.len]) |node_id|
            try self.inferRequiredLiveInputsNode(function_id, node_id, required);
        if (block.ret_val) |value| {
            const nodes = self.graph.node_refs.items[block.nodes.start..][0..block.nodes.len];
            if (std.mem.indexOfScalar(graph_mod.GlobalNodeId, nodes, value) == null) try self.inferRequiredLiveInputsNode(function_id, value, required);
        }
    }

    fn inferRequiredLiveInputsNode(
        self: *Infer,
        function_id: graph_mod.GlobalFunctionId,
        node_id: graph_mod.GlobalNodeId,
        required: *std.array_list.Managed(facts.InputPath),
    ) anyerror!void {
        const node = self.graph.node(node_id);
        if (self.access_sink != null) try self.recordNodeAccess(function_id, node_id);
        if (pointerUseOperand(node.content)) |pointer|
            try self.recordPointerUseRequirement(function_id, pointer, required);

        switch (node.content) {
            .binding_declaration => |binding| {
                const record = self.graph.binding(binding);
                if (!record.deferred_initialization) if (record.initialization) |initialization|
                    try self.inferRequiredLiveInputsNode(function_id, initialization, required);
            },
            .assignment => |assignment| try self.inferRequiredLiveInputsNode(function_id, assignment.value, required),
            .move_value, .denied_implicit_copy, .address_of => |value| try self.inferRequiredLiveInputsNode(function_id, value, required),
            .dereference => |value| try self.inferRequiredLiveInputsNode(function_id, value.pointer, required),
            .array_index => |index| {
                try self.inferRequiredLiveInputsNode(function_id, index.array_ptr, required);
                try self.inferRequiredLiveInputsNode(function_id, index.index, required);
            },
            .array_store => |store| {
                try self.inferRequiredLiveInputsNode(function_id, store.array_ptr, required);
                try self.inferRequiredLiveInputsNode(function_id, store.index, required);
                try self.inferRequiredLiveInputsNode(function_id, store.value, required);
            },
            .pointer_assignment => |assignment| {
                try self.inferRequiredLiveInputsNode(function_id, assignment.pointer, required);
                try self.inferRequiredLiveInputsNode(function_id, assignment.value, required);
            },
            .struct_field_access => |access| try self.inferRequiredLiveInputsNode(function_id, access.value, required),
            .choice_payload_access => |access| try self.inferRequiredLiveInputsNode(function_id, access.value, required),
            .explicit_cast => |cast| try self.inferRequiredLiveInputsNode(function_id, cast.value, required),
            .struct_field_store => |store| {
                try self.inferRequiredLiveInputsNode(function_id, store.struct_ptr, required);
                try self.inferRequiredLiveInputsNode(function_id, store.value, required);
            },
            .struct_value_literal => |literal| {
                for (self.graph.value_fields.items[literal.fields.start..][0..literal.fields.len]) |field|
                    try self.inferRequiredLiveInputsNode(function_id, field.value, required);
            },
            .list_literal => |literal| {
                for (self.graph.node_refs.items[literal.elements.start..][0..literal.elements.len]) |element|
                    try self.inferRequiredLiveInputsNode(function_id, element, required);
            },
            .array_literal => |literal| {
                for (self.graph.node_refs.items[literal.elements.start..][0..literal.elements.len]) |element|
                    try self.inferRequiredLiveInputsNode(function_id, element, required);
            },
            .choice_literal => |literal| {
                if (literal.payload) |payload| try self.inferRequiredLiveInputsNode(function_id, payload, required);
            },
            .function_call => |call| {
                if (call.callee_value) |value| try self.inferRequiredLiveInputsNode(function_id, value, required);
                try self.inferRequiredLiveInputsNode(function_id, call.input, required);
                if (self.engine.summaryFor(call.callee)) |summary|
                    try self.substituteRequiredLiveInputs(function_id, self.requiredInputPaths(summary), call.input, required);
            },
            .virtual_call => |virtual_call_id| {
                const call = self.graph.virtual_calls.items[@intFromEnum(virtual_call_id)];
                try self.inferRequiredLiveInputsNode(function_id, call.handle, required);
                try self.inferRequiredLiveInputsNode(function_id, call.input, required);
                if (try self.virtualSummary(call.safety_methods)) |summary|
                    try self.substituteRequiredLiveInputsWithOverride(
                        function_id,
                        self.requiredInputPaths(summary),
                        call.input,
                        required,
                        null,
                    );
            },
            .virtualize => |virtualize_id| try self.inferRequiredLiveInputsNode(
                function_id,
                self.graph.virtualizes.items[@intFromEnum(virtualize_id)].value,
                required,
            ),
            .binary_operation => |operation| {
                try self.inferRequiredLiveInputsNode(function_id, operation.left, required);
                try self.inferRequiredLiveInputsNode(function_id, operation.right, required);
            },
            .comparison => |comparison| {
                try self.inferRequiredLiveInputsNode(function_id, comparison.left, required);
                try self.inferRequiredLiveInputsNode(function_id, comparison.right, required);
            },
            .logical_operation => |operation| {
                try self.inferRequiredLiveInputsNode(function_id, operation.left, required);
                try self.inferRequiredLiveInputsNode(function_id, operation.right, required);
            },
            .nullable_unwrap_or => |unwrap_id| {
                const unwrap = self.graph.nullable_unwraps.items[@intFromEnum(unwrap_id)];
                try self.inferRequiredLiveInputsNode(function_id, unwrap.nullable_value, required);
                try self.inferRequiredLiveInputsNode(function_id, unwrap.fallback_value, required);
            },
            .error_propagation => |propagation_id| {
                const propagation = self.graph.error_propagations.items[@intFromEnum(propagation_id)];
                try self.inferRequiredLiveInputsNode(function_id, propagation.errable_value, required);
                try self.inferRequiredLiveInputsRange(function_id, propagation.cleanup_nodes, required);
            },
            .if_statement => |statement| {
                try self.inferRequiredLiveInputsNode(function_id, statement.condition, required);
                try self.inferRequiredLiveInputsBlock(function_id, statement.then_block, required);
                if (statement.else_block) |child| try self.inferRequiredLiveInputsBlock(function_id, child, required);
            },
            .while_statement => |statement| {
                try self.inferRequiredLiveInputsNode(function_id, statement.condition, required);
                try self.inferRequiredLiveInputsBlock(function_id, statement.body, required);
            },
            .for_statement => |statement| {
                if (statement.init) |initialization| try self.inferRequiredLiveInputsNode(function_id, initialization, required);
                try self.inferRequiredLiveInputsNode(function_id, statement.condition, required);
                if (statement.increment) |increment| try self.inferRequiredLiveInputsNode(function_id, increment, required);
                try self.inferRequiredLiveInputsBlock(function_id, statement.body, required);
            },
            .switch_statement => |switch_id| {
                const statement = self.graph.switches.items[@intFromEnum(switch_id)];
                try self.inferRequiredLiveInputsNode(function_id, statement.expression, required);
                for (self.graph.switch_cases.items[statement.cases.start..][0..statement.cases.len]) |case| {
                    try self.inferRequiredLiveInputsNode(function_id, case.value, required);
                    try self.inferRequiredLiveInputsBlock(function_id, case.body, required);
                }
                if (statement.default_block) |child| try self.inferRequiredLiveInputsBlock(function_id, child, required);
            },
            .return_statement => |statement| {
                if (statement.expression) |expression| try self.inferRequiredLiveInputsNode(function_id, expression, required);
                try self.inferRequiredLiveInputsRange(function_id, statement.cleanup, required);
            },
            .code_block, .value_sequence, .replacement => |child| try self.inferRequiredLiveInputsBlock(function_id, child, required),

            .auto_deinit_binding => |auto_id| try self.inferAutoDeinitRequiredLiveInputs(function_id, auto_id, required),
            else => {},
        }
    }

    fn inferRequiredLiveInputsRange(
        self: *Infer,
        function_id: graph_mod.GlobalFunctionId,
        range: graph_mod.NodeRange,
        required: *std.array_list.Managed(facts.InputPath),
    ) anyerror!void {
        for (self.graph.node_refs.items[range.start..][0..range.len]) |node|
            try self.inferRequiredLiveInputsNode(function_id, node, required);
    }

    const ReferenceStore = struct { pointer: graph_mod.GlobalNodeId, value: graph_mod.GlobalNodeId, projection: ?facts.StorageSelector = null };

    fn referenceStore(self: *Infer, node: graph_mod.GlobalNodeId) ?ReferenceStore {
        return switch (self.graph.node(node).content) {
            .pointer_assignment => |write| .{ .pointer = write.pointer, .value = write.value },
            .struct_field_store => |write| .{
                .pointer = write.struct_ptr,
                .value = write.value,
                .projection = .{ .projection = .{ .field = write.field_index } },
            },
            .array_store => |write| .{
                .pointer = write.array_ptr,
                .value = write.value,
                .projection = .{ .projection = if (self.staticIndex(write.index)) |index| .{ .static_index = index } else .dynamic_index },
            },
            else => null,
        };
    }

    /// Use the same caller-relative place substitution as temporal summaries,
    /// but retain accesses even when no initialization/generation changes.
    fn recordNodeAccess(self: *Infer, function: graph_mod.GlobalFunctionId, node: graph_mod.GlobalNodeId) !void {
        const previous = self.reading_access_targets;
        self.reading_access_targets = true;
        defer self.reading_access_targets = previous;
        const sink = self.access_sink.?;
        const stored: ?graph_mod.GlobalNodeId = switch (self.graph.node(node).content) {
            .pointer_assignment => |write| write.value,
            .struct_field_store => |write| write.value,
            .array_store => |write| write.value,
            else => null,
        };
        if (stored) |value| if (self.graph.node(value).ty) |ty| {
            // Replacing a reference slot has a known storage footprint. Later
            // traversals through reference slots still need conservative alias
            // handling; do not publish stale observation relations either.
            if (self.typeContainsPointer(ty)) sink.reference_writes = true;
        };
        switch (self.graph.node(node).content) {
            .binding_use => |binding| try self.recordGlobalAccess(binding, .read),
            .assignment => |write| {
                try self.recordGlobalAccess(write.binding, .write);
                if (self.typeContainsPointer(self.graph.binding(write.binding).ty)) sink.unstable_targets = true;
            },
            .move_value => |value| {
                if (self.graph.node(value).ty) |ty| {
                    if (self.typeContainsPointer(ty)) sink.unstable_targets = true;
                }
            },
            .dereference => |read| try self.recordPointeeAccess(function, read.pointer, null, .read),
            .array_index => |read| try self.recordPointeeAccess(function, read.array_ptr, if (self.staticIndex(read.index)) |index| .{ .static_index = index } else .dynamic_index, .read),
            .pointer_assignment => |write| try self.recordPointeeAccess(function, write.pointer, null, .write),
            .struct_field_store => |write| try self.recordPointeeAccess(function, write.struct_ptr, .{ .field = write.field_index }, .write),
            .array_store => |write| try self.recordPointeeAccess(function, write.array_ptr, if (self.staticIndex(write.index)) |index| .{ .static_index = index } else .dynamic_index, .write),
            .function_call => |call| {
                if (self.graph.function(call.callee).safety_primitive == .task_input_handoff) {
                    if (self.structArguments(call.input)) |arguments|
                        try self.recordRetiredOwner(function, .{ .input_index = 0 }, arguments);
                    return;
                }
                if (self.graph.function(call.callee).safety_primitive == .require_task_input_transfer) {
                    const arguments = self.structArguments(call.input) orelse {
                        sink.unresolved_transfer = true;
                        return;
                    };
                    try self.recordTransferRequirement(function, .{ .input_index = 0, .projections = &.{.dereference} }, arguments);
                    return;
                }
                if (self.engine.summaryFor(call.callee)) |summary| {
                    try self.composeAccesses(function, summary, call.input, null, call.callee);
                } else sink.unknown = true;
            },
            .virtual_call => |id| {
                const call = self.graph.virtual_calls.items[@intFromEnum(id)];
                var summary = try self.virtualSummary(call.safety_methods) orelse {
                    sink.unknown = true;
                    return;
                };
                if (summary.unknown_access and summary.guarded_effects.len == 0 and
                    self.graph.node(call.handle).content == .address_of)
                {
                    const descriptor = self.graph.node(call.handle).content.address_of;
                    if (try self.entryVirtualDescriptor(function, descriptor, 0)) |target| {
                        try sink.deferVirtualAccess(.{ .target = target, .mode = .write, .virtual_method = call.method_index }, false);
                        summary.unknown_access = false;
                    }
                }
                try self.composeAccesses(function, summary, call.input, null, null);
            },
            .captured_expression => sink.unknown = true,
            // Numeric induction and bounded array indexing do not change a
            // reference route. Only close loop footprints when this complete
            // scan finds no operation that can change a reference-bearing slot.
            // This deliberately uses a whole-function restriction rather than
            // guessing loop-carried alias targets from final binding values.
            .while_statement, .for_statement => sink.has_loops = true,
            else => {},
        }
    }

    fn recordGlobalAccess(self: *Infer, binding: graph_mod.GlobalBindingId, mode: facts.AccessMode) !void {
        if (!self.module_bindings.contains(binding) or types.isStaticBinding(self.graph, binding)) return;
        try self.access_sink.?.addGlobal(@intFromEnum(binding), mode);
    }

    fn retainAccessTargets(self: *Infer, binding: graph_mod.GlobalBindingId, paths: []const facts.InputPath) !void {
        if (paths.len == 0) return;
        var joined = std.array_list.Managed(facts.InputPath).init(self.allocator);
        try joined.appendSlice(self.access_place_bindings.get(binding) orelse &.{});
        for (paths) |path| try appendInputPath(&joined, path);
        try self.access_place_bindings.put(binding, try joined.toOwnedSlice());
    }

    fn accessTargets(self: *Infer, function: graph_mod.GlobalFunctionId, value: graph_mod.GlobalNodeId) ![]const facts.InputPath {
        if (self.graph.node(value).ty) |ty| if (!self.typeContainsPointer(ty)) return &.{};
        const previous = self.reading_access_targets;
        self.reading_access_targets = true;
        defer self.reading_access_targets = previous;
        return self.inferInputPaths(function, value);
    }

    fn entryVirtualDescriptor(self: *Infer, function: graph_mod.GlobalFunctionId, node: graph_mod.GlobalNodeId, depth: usize) anyerror!?facts.InputPath {
        if (depth >= 64) return null;
        return switch (self.graph.node(node).content) {
            .binding_use => |binding| blk: {
                const record = self.graph.binding(binding);
                if (record.mutability != .constant or self.module_bindings.contains(binding)) break :blk null;
                if (self.inputIndex(function, binding)) |index| break :blk .{ .input_index = index };
                break :blk try self.entryVirtualDescriptor(function, record.initialization orelse break :blk null, depth + 1);
            },
            .dereference => |read| blk: {
                const pointer = self.graph.node(read.pointer).content;
                if (pointer != .binding_use or self.graph.binding(pointer.binding_use).mutability != .constant) break :blk null;
                const index = self.inputIndex(function, pointer.binding_use) orelse break :blk null;
                break :blk .{ .input_index = index, .projections = try self.allocator.dupe(facts.Projection, &.{.dereference}) };
            },
            .struct_field_access => |field| blk: {
                var path = (try self.entryVirtualDescriptor(function, field.value, depth + 1)) orelse break :blk null;
                path.projections = try self.appendProjection(path.projections, .{ .field = field.field_index });
                break :blk path;
            },
            .array_index => |access| blk: {
                const index = self.staticIndex(access.index) orelse break :blk null;
                const pointer = self.graph.node(access.array_ptr).content;
                if (pointer != .address_of) break :blk null;
                var path = (try self.entryVirtualDescriptor(function, pointer.address_of, depth + 1)) orelse break :blk null;
                path.projections = try self.appendProjection(path.projections, .{ .static_index = index });
                break :blk path;
            },
            .move_value => |value| try self.entryVirtualDescriptor(function, value, depth + 1),
            else => null,
        };
    }

    pub fn transferArgumentPath(self: *Infer, function: graph_mod.GlobalFunctionId, target: facts.InputPath, argument_node: graph_mod.GlobalNodeId) !?facts.InputPath {
        if (target.storage_domain != null) return null;
        var argument = argument_node;
        var suffix = target.projections;
        if (self.graph.node(argument).content == .address_of and suffix.len != 0 and suffix[0] == .dereference) {
            argument = self.graph.node(argument).content.address_of;
            suffix = suffix[1..];
        }
        var path = (try self.entryVirtualDescriptor(function, argument, 0)) orelse return null;
        path.projections = try std.mem.concat(self.allocator, facts.Projection, &.{ path.projections, suffix });
        return path;
    }

    fn recordRetiredOwner(self: *Infer, function: graph_mod.GlobalFunctionId, target: facts.InputPath, arguments: []const graph_mod.ValueField) !void {
        if (target.input_index >= arguments.len) return;
        if (try self.transferArgumentPath(function, target, arguments[target.input_index].value)) |path|
            try appendInputPath(&self.access_sink.?.retired_owners, path);
    }

    fn recordTransferRequirement(self: *Infer, function: graph_mod.GlobalFunctionId, target: facts.InputPath, arguments: []const graph_mod.ValueField) !void {
        if (target.input_index >= arguments.len) return;
        if (try self.transferArgumentPath(function, target, arguments[target.input_index].value)) |path|
            try appendInputPath(&self.access_sink.?.transfers, path);
    }

    fn recordPointeeAccess(self: *Infer, function: graph_mod.GlobalFunctionId, pointer: graph_mod.GlobalNodeId, projection: ?facts.Projection, mode: facts.AccessMode) !void {
        return self.recordPointeeAccessPath(function, pointer, if (projection) |child| &.{child} else &.{}, mode);
    }

    fn recordPointeeAccessPath(self: *Infer, function: graph_mod.GlobalFunctionId, pointer: graph_mod.GlobalNodeId, projections: []const facts.Projection, mode: facts.AccessMode) anyerror!void {
        var paths = try self.inferPointeePaths(function, pointer);
        for (projections) |child| paths = try self.projectInputPaths(paths, child);
        const signature = self.graph.function(function);
        for (paths) |path| {
            if (path.input_index >= signature.input.len) continue;
            const ty = self.graph.fields.items[signature.input.start + path.input_index].ty;
            // Addressing the local copy of a by-value scalar/record does not
            // grant access to its caller's storage. A reference leaf does.
            // A structural access through the shared input can only originate
            // in its owner's audited view. Following a stored reference crosses
            // that boundary and keeps the ordinary referent obligation.
            const input = self.graph.semanticType(ty);
            if (input == .pointer and input.pointer.mutability == .concurrent and
                path.storage_domain == null and for (path.projections) |step|
            {
                if (step == .dereference) break false;
            } else true)
                continue;
            if (self.pathReachesReferent(ty, path.projections))
                try self.access_sink.?.addInput(path, mode);
        }
        // Local addresses do not escape into the caller's effect set. Global
        // addresses do, including aliases whose initializers retain the address.
        const targets = try self.localAddressTargets(pointer);
        for (targets) |target| try self.recordAddressedAccess(function, target, projections, mode);
        if (paths.len == 0 and targets.len == 0) {
            const effect = try self.inferExpression(function, pointer);
            if (effect.reference_relation) |relation| if (!facts.ReferenceRelation.implies(relation.grade, .contained) and self.embeddedInputReference(function, relation.source)) {
                const numeric_write = mode == .write and projections.len == 0 and self.checkedNumericBacking(pointer, relation);
                try self.access_sink.?.addBackingInput(relation.source, mode, true, numeric_write);
                return;
            };
            // Array-valued operands address their own structural storage; they
            // are not unknown pointer targets. Preserve global/subobject reads.
            if (self.graph.node(pointer).ty) |ty| {
                if (self.graph.semanticType(ty) == .array) {
                    try self.recordAddressedAccess(function, pointer, projections, mode);
                    return;
                }
            }
            self.access_sink.?.unknown = true;
        }
    }

    // Preserve the complete selected subobject when an addressed expression
    // reaches a caller referent. Only module effects collapse to whole bindings.
    fn recordAddressedAccess(self: *Infer, function: graph_mod.GlobalFunctionId, node: graph_mod.GlobalNodeId, projections: []const facts.Projection, mode: facts.AccessMode) anyerror!void {
        switch (self.graph.node(node).content) {
            .binding_use => |binding| try self.recordGlobalAccess(binding, mode),
            .struct_field_access => |field| try self.recordAddressedAccess(function, field.value, try std.mem.concat(self.allocator, facts.Projection, &.{ &.{.{ .field = field.field_index }}, projections }), mode),
            .choice_payload_access => |field| {
                const ty = self.graph.node(field.value).ty orelse {
                    self.access_sink.?.unknown = true;
                    return;
                };
                const index = self.variantIndex(ty, field.variant) orelse {
                    self.access_sink.?.unknown = true;
                    return;
                };
                try self.recordAddressedAccess(function, field.value, try std.mem.concat(self.allocator, facts.Projection, &.{ &.{.{ .variant = index }}, projections }), mode);
            },
            .dereference => |read| try self.recordPointeeAccessPath(function, read.pointer, projections, mode),
            .array_index => |read| {
                const index: facts.Projection = if (self.staticIndex(read.index)) |index| .{ .static_index = index } else .dynamic_index;
                try self.recordPointeeAccessPath(function, read.array_ptr, try std.mem.concat(self.allocator, facts.Projection, &.{ &.{index}, projections }), mode);
            },
            else => {},
        }
    }

    fn recordRegionLocatingReads(self: *Infer, effect: facts.ValueEffect) !void {
        const sink = self.access_sink.?;
        for (effect.input_generation_dependencies) |path| try sink.addInput(path, .read);
        for (effect.input_domains) |domain| {
            // A locating read through another region is not a direct read of
            // this receiver's domain. Flat paths cannot encode both selectors.
            if (domain.path.storage_domain != null) {
                sink.unknown = true;
                continue;
            }
            var path = domain.path;
            path.storage_domain = domain.domain_index;
            try sink.addInput(path, .read);
        }
        // Region selectors carry no ownership or value reconstruction. A new
        // effect form must be handled explicitly before it can authorize access.
        var remaining = effect;
        remaining.input_generation_dependencies = &.{};
        remaining.input_domains = &.{};
        if (!facts.isEmptyValue(remaining)) sink.unknown = true;
    }

    /// Conditional post-values can retarget a later loop iteration even when
    /// the common normal-return post-state leaves the slot unchanged.
    /// Residual writes can retarget an access for the same reason, including
    /// when the summary bounds their destination to an input route.
    fn accessTargetsMayChange(self: *Infer, summary: facts.SafetySummary, callee: ?graph_mod.GlobalFunctionId) bool {
        if (summary.unknown_access or summary.opaque_storage_effects.len != 0 or
            summary.opaque_storage_empties.len != 0 or summary.invalidated_domains.len != 0)
            return true;
        if (self.accessPostTargetsMayChange(summary.input_post_states, callee)) return true;
        for (summary.outcome_post_states) |outcome| {
            if (outcome.invalidated_domains.len != 0 or outcome.opaque_storage_empties.len != 0 or
                self.accessPostTargetsMayChange(outcome.input_post_states, callee)) return true;
        }
        for (summary.global_accesses) |access| {
            if (access.mode == .write and self.typeContainsPointer(self.graph.binding(@enumFromInt(access.binding)).ty)) return true;
        }
        for (summary.guarded_effects) |guard| {
            if (!guard.conditions.impossible and self.accessTargetsMayChange(guard.effects.*, callee)) return true;
        }
        return false;
    }

    fn accessPostTargetsMayChange(self: *Infer, posts: []const facts.PlacePostState, callee: ?graph_mod.GlobalFunctionId) bool {
        if (posts.len == 0) return false;
        const id = callee orelse return true;
        for (posts) |post| {
            const selected = @import("access_bounds.zig").selectedType(self.graph, self.graph.function(id), post.target) catch return true;
            if (self.typeContainsPointer(selected.ty)) return true;
        }
        return false;
    }

    fn onlyDirectCall(self: *const Infer, function: graph_mod.GlobalFunctionId, input: graph_mod.GlobalNodeId, callee: ?graph_mod.GlobalFunctionId) bool {
        const id = callee orelse return false;
        const body = self.graph.function(function).body orelse return false;
        const block = self.graph.blocks.items[@intFromEnum(body)];
        if (block.nodes.len != 1) return false;
        const node = self.graph.node(self.graph.node_refs.items[block.nodes.start]).content;
        return node == .function_call and node.function_call.callee_value == null and node.function_call.callee == id and node.function_call.input == input;
    }

    fn composeAccesses(self: *Infer, function: graph_mod.GlobalFunctionId, summary: facts.SafetySummary, input: graph_mod.GlobalNodeId, override: ?SymbolicInputOverride, callee: ?graph_mod.GlobalFunctionId) !void {
        const previous = self.reading_access_targets;
        self.reading_access_targets = true;
        defer self.reading_access_targets = previous;
        const sink = self.access_sink.?;
        sink.unknown = sink.unknown or summary.unknown_access;
        sink.unresolved_transfer = sink.unresolved_transfer or summary.unresolved_transfer;
        if (self.accessTargetsMayChange(summary, callee)) sink.unstable_targets = true;
        if (callee) |id| for (summary.input_post_states) |post| {
            if (post.initialization == .preserved) continue;
            const selected = @import("access_bounds.zig").selectedType(self.graph, self.graph.function(id), post.target) catch {
                sink.reference_writes = true;
                continue;
            };
            if (self.typeContainsPointer(selected.ty)) sink.reference_writes = true;
        };
        for (summary.global_accesses) |access| {
            try sink.addGlobal(access.binding, access.mode);
            if (access.mode == .write and self.typeContainsPointer(self.graph.binding(@enumFromInt(access.binding)).ty))
                sink.unstable_targets = true;
        }
        const arguments = self.structArguments(input) orelse {
            if (summary.input_accesses.len != 0) sink.unknown = true;
            if (summary.required_transfers.len != 0 or summary.retired_input_owners.len != 0) sink.unresolved_transfer = true;
            return;
        };
        for (summary.retired_input_owners) |target| {
            if (override != null) {
                sink.unresolved_transfer = true;
                break;
            }
            try self.recordRetiredOwner(function, target, arguments);
        }
        for (summary.required_transfers) |target| {
            if (override != null) {
                sink.unresolved_transfer = true;
                break;
            }
            try self.recordTransferRequirement(function, target, arguments);
        }
        for (summary.input_accesses) |access| {
            if (access.virtual_method) |method| {
                if (access.execution_output_path != null) {
                    if (override == null and access.target.input_index < arguments.len) {
                        const argument = arguments[access.target.input_index].value;
                        if (try self.transferArgumentPath(function, access.target, argument)) |origin| {
                            var translated = access;
                            translated.target = origin;
                            try sink.addVirtualAccess(translated);
                            continue;
                        }
                        if (try self.stagedOutputEffect(function, argument, access.target.projections)) |output| {
                            var descriptor = output.*;
                            for (access.execution_output_path.?) |projection|
                                descriptor = try self.projectStagedOutput(descriptor, projection);
                            if (!descriptor.reference_target_incomplete) {
                                if (std.mem.indexOfScalar(u32, descriptor.virtual_no_access, method) != null) continue;
                                if (descriptor.virtual_receiver_input) |source| {
                                    var translated = access;
                                    translated.target = source;
                                    translated.execution_output_path = null;
                                    try sink.addVirtualAccess(translated);
                                    continue;
                                }
                            }
                        }
                    }
                    sink.unknown = true;
                    continue;
                }
                // Cleanup supplies the value actually held at this point.
                // Its projected descriptor proof describes that snapshot even
                // when earlier operations changed other access targets.
                if (override) |captured| {
                    if (captured.input_index == access.target.input_index and access.target.projections.len != 0 and
                        access.target.projections[0] == .dereference and access.target.storage_domain == null)
                    {
                        var descriptor = captured.effect;
                        if (descriptor.task_output) |selection| {
                            var translated = access;
                            translated.target = selection.receipt;
                            translated.execution_output_path = try std.mem.concat(self.allocator, facts.Projection, &.{ selection.projection, access.target.projections[1..] });
                            try sink.addVirtualAccess(translated);
                            continue;
                        }
                        for (access.target.projections[1..]) |projection|
                            descriptor = try self.projectValueEffect(descriptor, projection);
                        if (!descriptor.reference_target_incomplete and
                            std.mem.indexOfScalar(u32, descriptor.virtual_no_access, method) != null) continue;
                        if (!descriptor.reference_target_incomplete) if (descriptor.virtual_receiver_input) |origin| {
                            var translated = access;
                            translated.target = origin;
                            try sink.addVirtualAccess(translated);
                            continue;
                        };
                    }
                }
                if (override == null and access.target.input_index < arguments.len) {
                    var argument = arguments[access.target.input_index].value;
                    var suffix = access.target.projections;
                    if (self.graph.node(argument).content == .address_of and suffix.len != 0 and suffix[0] == .dereference) {
                        argument = self.graph.node(argument).content.address_of;
                        suffix = suffix[1..];
                    }
                    if (try self.entryVirtualDescriptor(function, argument, 0)) |origin| {
                        var translated = access;
                        translated.target = origin;
                        translated.target.projections = try std.mem.concat(self.allocator, facts.Projection, &.{ origin.projections, suffix });
                        // A sole direct call transports its already verified
                        // entry selection before applying its postconditions.
                        // This includes consuming a field during cleanup.
                        try sink.deferVirtualAccess(translated, arguments.len == 1 and self.onlyDirectCall(function, input, callee));
                        continue;
                    }
                }
                sink.unknown = true;
                continue;
            }
            if (access.target.storage_domain) |domain| {
                if (access.target.input_index < arguments.len) {
                    const argument = arguments[access.target.input_index].value;
                    var value = (try self.localPointeeEffect(function, argument)) orelse try self.inferExpression(function, argument);
                    for (access.target.projections) |projection| value = try self.projectValueEffect(value, projection);
                    for (value.domain_values) |mapped| if (mapped.domain_index == domain) {
                        if (mapped.required_reads) |reads| try self.recordRegionLocatingReads(reads.*);
                    };
                }
                const paths = try self.substituteRequiredInputPath(function, access.target, arguments, override);
                if (paths.len == 0) sink.unknown = true;
                for (paths) |path| {
                    if (path.storage_domain == null and domain == @import("access_bounds.zig").receiver_domain) {
                        try sink.addInput(path, access.mode);
                    } else if (path.storage_domain == null) {
                        const mapped = @import("access_bounds.zig").region(self.allocator, self.graph, self.graph.function(function), path, access.mode) catch |err| {
                            if (err == error.OutOfMemory) return err;
                            sink.unknown = true;
                            continue;
                        };
                        for (mapped) |item| try sink.addInput(item.target, item.mode);
                    } else if (domain == @import("access_bounds.zig").receiver_domain) {
                        const selected = @import("access_bounds.zig").selectedType(self.graph, self.graph.function(function), path) catch {
                            sink.unknown = true;
                            continue;
                        };
                        var target = path;
                        if (self.graph.semanticType(selected.ty) != .virtual) target.storage_domain = null;
                        try sink.addInput(target, access.mode);
                    } else try sink.addInput(path, access.mode);
                }
                continue;
            }
            const paths = if (access.backing)
                try self.substituteReferenceObservationPath(function, access.target, arguments, override)
            else
                try self.substituteInputPath(function, access.target, arguments, override, .place);
            const signature = self.graph.function(function);
            var external = false;
            for (paths) |path| {
                if (path.input_index >= signature.input.len) {
                    sink.unknown = true;
                    continue;
                }
                const ty = self.graph.fields.items[signature.input.start + path.input_index].ty;
                // A callee can modify a field in our local copy without touching
                // caller storage. Crossing a reference leaf retains its effect.
                if (access.backing or self.pathReachesReferent(ty, path.projections)) {
                    external = true;
                    try sink.addBackingInput(path, access.mode, access.backing, access.numeric_backing_write);
                }
            }
            if (paths.len != 0) {
                if (!external and access.mode == .write and access.target.input_index < arguments.len) if (callee) |id| {
                    const selected = @import("access_bounds.zig").selectedType(self.graph, self.graph.function(id), access.target) catch {
                        sink.unknown = true;
                        continue;
                    };
                    // A copied aggregate is local storage, but an unresolved
                    // pointer to it cannot update our later returned facts.
                    // Losing that destination must not preserve its old value.
                    if (self.typeContainsPointer(selected.ty) and (try self.localAddressTargets(arguments[access.target.input_index].value)).len == 0)
                        sink.unknown = true;
                };
                continue;
            }
            if (access.target.input_index >= arguments.len) {
                sink.unknown = true;
                continue;
            }
            if (access.backing) {
                // A local receipt locates the receipt slot, not the backing.
                // Keep the write unknown until the backing itself has a route
                // to the caller or a proved private acquisition.
                sink.unknown = true;
                continue;
            }
            const argument = arguments[access.target.input_index].value;
            const targets = try self.localAddressTargets(argument);
            for (targets) |target| try self.recordAddressedAccess(function, target, &.{}, access.mode);
            // By-value local copies can contain references whose targets are
            // unknown here. Preserve uncertainty instead of treating them as
            // private merely because their lifetime has no input dependency.
            if (targets.len == 0) sink.unknown = true;
        }
    }

    fn recordPointerUseRequirement(
        self: *Infer,
        function_id: graph_mod.GlobalFunctionId,
        pointer: graph_mod.GlobalNodeId,
        required: *std.array_list.Managed(facts.InputPath),
    ) !void {
        const effect = try self.inferExpression(function_id, pointer);
        if (self.collecting_opaque_requirements) {
            // Backing-owner identities originate in trusted slot establishment.
            // Reading a region anchor validates storage, not stored elements.
            for (effect.input_owned_roots) |path| try appendInputPath(required, path);
            return;
        }
        const paths = try self.symbolicSourcePaths(function_id, pointer, effect);
        for (paths) |path| try appendInputPath(required, path);
        // Using a pointer loaded through another pointer requires the loaded
        // reference's lifetime, independently of its containing slot's storage.
        if (self.graph.node(pointer).content == .dereference) {
            for (try self.projectInputPaths(paths, .dereference)) |path|
                try appendInputPath(required, path);
        }
    }

    fn symbolicSourcePaths(
        self: *Infer,
        function_id: graph_mod.GlobalFunctionId,
        node_id: graph_mod.GlobalNodeId,
        effect: facts.ValueEffect,
    ) ![]const facts.InputPath {
        const direct = try self.inferInputPaths(function_id, node_id);
        if (direct.len != 0) return direct;
        return self.opaqueGenerationSourcePaths(effect);
    }

    fn requiredInputPaths(self: *Infer, summary: facts.SafetySummary) []const facts.InputPath {
        return if (self.collecting_opaque_requirements) summary.required_opaque_inputs else summary.required_live_inputs;
    }

    fn substituteRequiredLiveInputs(
        self: *Infer,
        function_id: graph_mod.GlobalFunctionId,
        callee_required: []const facts.InputPath,
        input: graph_mod.GlobalNodeId,
        required: *std.array_list.Managed(facts.InputPath),
    ) !void {
        try self.substituteRequiredLiveInputsWithOverride(function_id, callee_required, input, required, null);
    }

    fn substituteRequiredLiveInputsWithOverride(
        self: *Infer,
        function_id: graph_mod.GlobalFunctionId,
        callee_required: []const facts.InputPath,
        input: graph_mod.GlobalNodeId,
        required: *std.array_list.Managed(facts.InputPath),
        override: ?SymbolicInputOverride,
    ) !void {
        const arguments = self.structArguments(input) orelse return;
        for (callee_required) |path| {
            if (path.input_index >= arguments.len) continue;
            const substituted = try self.substituteRequiredInputPath(function_id, path, arguments, override);
            for (substituted) |candidate| try appendInputPath(required, candidate);
            if (self.collecting_opaque_requirements and path.projections.len == 0) {
                const effect = try self.inferExpression(function_id, arguments[path.input_index].value);
                for (effect.input_owned_roots) |owner| try appendInputPath(required, owner);
            }
        }
    }

    // Keep local addresses separate from reference value effects: projections
    // in a callee describe the pointee, rather than fields of the pointer.
    // Resolve its value at the use site instead of freezing an initializer's
    // dependencies. Assignment retains possible targets across control flow.
    fn localAddressTargets(self: *Infer, node_id: graph_mod.GlobalNodeId) ![]const graph_mod.GlobalNodeId {
        if (self.evaluated_values) |evaluated| if (evaluated.get(node_id)) |entry| if (entry.addresses) |addresses| return addresses;
        return switch (self.graph.node(node_id).content) {
            .address_of => |value| blk: {
                const targets = try self.allocator.alloc(graph_mod.GlobalNodeId, 1);
                targets[0] = value;
                break :blk targets;
            },
            .value_sequence, .replacement => |block| blk: {
                const value = self.graph.blocks.items[@intFromEnum(block)].ret_val orelse break :blk &.{};
                break :blk try self.localAddressTargets(value);
            },
            .function_call => |call| blk: {
                // These checked primitives preserve the physical base address;
                // lifetime-only dependencies never establish this relation.
                switch (self.graph.function(call.callee).safety_primitive) {
                    .reinterpret_reference, .mutable_reinterpret_reference => {
                        const args = self.structArguments(call.input) orelse break :blk &.{};
                        if (args.len == 0) break :blk &.{};
                        break :blk try self.localAddressTargets(args[0].value);
                    },
                    else => break :blk &.{},
                }
            },
            .binding_use => |binding| self.local_address_bindings.get(binding) orelse &.{},
            .move_value, .denied_implicit_copy => |value| self.localAddressTargets(value),
            else => &.{},
        };
    }

    /// May-targets are used only to weaken local values after mutation. They
    /// never prove a complete destination set, forwarding identity or liveness.
    fn localMutationCandidates(self: *Infer, node: graph_mod.GlobalNodeId, depth: usize) anyerror![]const graph_mod.GlobalNodeId {
        if (self.evaluated_values) |evaluated| if (evaluated.get(node)) |entry| if (entry.mutation_targets) |targets| return targets;
        if (depth > 64) return &.{};
        if (self.graph.node(node).content == .binding_use) {
            const binding = self.graph.node(node).content.binding_use;
            if (self.local_mutation_candidates.get(binding)) |candidates| return candidates;
        }
        const exact = try self.localAddressTargets(node);
        if (exact.len != 0) return exact;
        return switch (self.graph.node(node).content) {
            .binding_use => |binding| blk: {
                const record = self.graph.binding(binding);
                // The initializer contributes possible aliases even when the
                // binding is writable; it is never a strong-update proof.
                break :blk try self.localMutationCandidates(record.initialization orelse break :blk &.{}, depth + 1);
            },
            .value_sequence, .replacement => |block| self.localMutationCandidates(self.graph.blocks.items[@intFromEnum(block)].ret_val orelse return &.{}, depth + 1),
            .move_value, .denied_implicit_copy => |value| self.localMutationCandidates(value, depth + 1),
            .struct_field_access => |field| self.projectLocalMutationCandidates(field.value, &.{.{ .field = field.field_index }}, depth + 1),
            .function_call => |call| blk: {
                const summary = self.engine.summaryFor(call.callee) orelse break :blk &.{};
                if (summary.outputs.len != 1) break :blk &.{};
                const args = self.structArguments(call.input) orelse break :blk &.{};
                var targets = std.array_list.Managed(graph_mod.GlobalNodeId).init(self.allocator);
                for (summary.outputs[0].input_dependencies) |dependency| {
                    const path = dependency.path;
                    if (dependency.validity_only or path.storage_domain != null or path.input_index >= args.len) continue;
                    // Returning a stored alias names its input field, not the
                    // enclosing record. Keep that projection when finding may-targets.
                    for (try self.projectLocalMutationCandidates(args[path.input_index].value, path.projections, depth + 1)) |target|
                        if (std.mem.indexOfScalar(graph_mod.GlobalNodeId, targets.items, target) == null) try targets.append(target);
                }
                break :blk try targets.toOwnedSlice();
            },
            else => &.{},
        };
    }

    // Select only an explicitly represented aggregate member. An aggregate's
    // other reference fields are not identities for this selected alias.
    fn projectLocalMutationCandidates(self: *Infer, node: graph_mod.GlobalNodeId, path: []const facts.Projection, depth: usize) anyerror![]const graph_mod.GlobalNodeId {
        if (depth > 64) return &.{};
        if (path.len == 0) return self.localMutationCandidates(node, depth + 1);
        return switch (self.graph.node(node).content) {
            .binding_use => |binding| blk: {
                var candidates = std.array_list.Managed(graph_mod.GlobalNodeId).init(self.allocator);
                if (self.graph.binding(binding).initialization) |initializer|
                    try candidates.appendSlice(try self.projectLocalMutationCandidates(initializer, path, depth + 1));
                for (self.local_mutation_projections.items) |entry| {
                    if (entry.binding != binding or entry.path.len != path.len) continue;
                    var matches = true;
                    for (entry.path, path) |a, b| if (!a.eql(b)) {
                        matches = false;
                        break;
                    };
                    if (!matches) continue;
                    for (entry.candidates) |candidate|
                        if (std.mem.indexOfScalar(graph_mod.GlobalNodeId, candidates.items, candidate) == null) try candidates.append(candidate);
                }
                break :blk try candidates.toOwnedSlice();
            },
            .value_sequence, .replacement => |block| self.projectLocalMutationCandidates(self.graph.blocks.items[@intFromEnum(block)].ret_val orelse return &.{}, path, depth + 1),
            .move_value, .denied_implicit_copy => |value| self.projectLocalMutationCandidates(value, path, depth + 1),
            .struct_field_access => |field| self.projectLocalMutationCandidates(field.value, try std.mem.concat(self.allocator, facts.Projection, &.{ &.{.{ .field = field.field_index }}, path }), depth + 1),
            .struct_value_literal => |literal| blk: {
                if (path[0] != .field or path[0].field >= literal.fields.len) break :blk &.{};
                const value = self.graph.value_fields.items[literal.fields.start + path[0].field].value;
                break :blk try self.projectLocalMutationCandidates(value, path[1..], depth + 1);
            },
            .function_call => |call| blk: {
                const summary = self.engine.summaryFor(call.callee) orelse break :blk &.{};
                if (summary.outputs.len != 1) break :blk &.{};
                const args = self.structArguments(call.input) orelse break :blk &.{};
                var selected = summary.outputs[0];
                for (path) |projection| selected = try self.projectValueEffect(selected, projection);
                var targets = std.array_list.Managed(graph_mod.GlobalNodeId).init(self.allocator);
                for (selected.input_dependencies) |dependency| {
                    const source = dependency.path;
                    if (dependency.validity_only or source.storage_domain != null or source.input_index >= args.len) continue;
                    for (try self.projectLocalMutationCandidates(args[source.input_index].value, source.projections, depth + 1)) |target|
                        if (std.mem.indexOfScalar(graph_mod.GlobalNodeId, targets.items, target) == null) try targets.append(target);
                }
                break :blk try targets.toOwnedSlice();
            },
            else => &.{},
        };
    }

    /// Snapshot all represented reference fields before publishing any update.
    /// Re-reading a replacement expression later would turn value copies into
    /// live aliases and can recurse through self-replacement indefinitely.
    fn collectProjectedMutationValues(self: *Infer, binding: graph_mod.GlobalBindingId, destination: []const facts.Projection, source: graph_mod.GlobalNodeId, source_path: []const facts.Projection, ty: graph_mod.GlobalTypeId, values: *std.array_list.Managed(LocalMutationProjection), depth: usize) anyerror!void {
        if (depth > 64 or !self.typeContainsPointer(ty)) return;
        if (self.graph.semanticType(ty) == .pointer) {
            const candidates = try self.projectLocalMutationCandidates(source, source_path, 0);
            if (candidates.len != 0) try values.append(.{
                .binding = binding,
                .path = try self.allocator.dupe(facts.Projection, destination),
                .candidates = candidates,
            });
            return;
        }
        const fields = types.fields(self.graph, ty) orelse return;
        for (self.graph.fields.items[fields.start..][0..fields.len], 0..) |field, index| {
            const projection = &[_]facts.Projection{.{ .field = @intCast(index) }};
            try self.collectProjectedMutationValues(binding, try std.mem.concat(self.allocator, facts.Projection, &.{ destination, projection }), source, try std.mem.concat(self.allocator, facts.Projection, &.{ source_path, projection }), field.ty, values, depth + 1);
        }
    }

    fn retainProjectedMutationValue(self: *Infer, target: graph_mod.GlobalNodeId, path: []const facts.Projection, value: graph_mod.GlobalNodeId) anyerror!void {
        switch (self.graph.node(target).content) {
            .binding_use => |binding| {
                var values = std.array_list.Managed(LocalMutationProjection).init(self.allocator);
                defer values.deinit();
                try self.collectProjectedMutationValues(binding, path, value, &.{}, self.graph.node(value).ty orelse return, &values, 0);
                try self.local_mutation_projections.appendSlice(values.items);
            },
            .struct_field_access => |field| try self.retainProjectedMutationValue(field.value, try std.mem.concat(self.allocator, facts.Projection, &.{ &.{.{ .field = field.field_index }}, path }), value),
            .dereference => |read| for (try self.localAddressTargets(read.pointer)) |local| try self.retainProjectedMutationValue(local, path, value),
            else => {},
        }
    }

    fn stagedOutputEffect(self: *Infer, function: graph_mod.GlobalFunctionId, argument: graph_mod.GlobalNodeId, projections: []const facts.Projection) !?*const facts.ValueEffect {
        if (projections.len == 0 or projections[0] != .dereference) return null;
        const content = self.graph.node(argument).content;
        if (content != .address_of) return null;
        var slot = try self.inferExpression(function, content.address_of);
        for (projections[1..]) |projection| slot = try self.projectValueEffect(slot, projection);
        return slot.staged_output;
    }

    fn projectStagedOutput(self: *Infer, value: facts.ValueEffect, projection: facts.Projection) !facts.ValueEffect {
        if (facts.representedProjection(value, projection)) |child| return child;
        switch (projection) {
            .field, .static_index => if (value.fields.len != 0 and !value.fields_are_updates) return .{},
            .variant => |index| {
                if (value.known_choice_variant) |known| if (known != index) return .{};
                if (value.variants.len != 0) return .{};
            },
            .dereference, .dynamic_index => return .{},
        }
        return self.projectValueEffect(value, projection);
    }

    fn localPointeeEffect(self: *Infer, function_id: graph_mod.GlobalFunctionId, node_id: graph_mod.GlobalNodeId) !?facts.ValueEffect {
        const targets = try self.localAddressTargets(node_id);
        if (targets.len == 0) return null;
        const ty = self.graph.node(targets[0]).ty;
        // These are captured addresses. Their contents are read at call
        // entry, after all arguments have been evaluated.
        var result = try self.inferCurrentExpression(function_id, targets[0]);
        for (targets[1..]) |target|
            result = try self.joinStorageAlternatives(ty, result, try self.inferCurrentExpression(function_id, target));
        return result;
    }

    fn substituteRequiredInputPath(
        self: *Infer,
        function_id: graph_mod.GlobalFunctionId,
        path: facts.InputPath,
        arguments: []const graph_mod.ValueField,
        override: ?SymbolicInputOverride,
    ) ![]const facts.InputPath {
        return self.substituteRequiredInputPathInContext(function_id, path, arguments, override, null);
    }

    fn substituteRequiredInputPathInContext(
        self: *Infer,
        function_id: graph_mod.GlobalFunctionId,
        path: facts.InputPath,
        arguments: []const graph_mod.ValueField,
        override: ?SymbolicInputOverride,
        context: ?*SubstitutionContext,
    ) ![]const facts.InputPath {
        if (path.storage_domain) |domain_index| {
            if (path.input_index >= arguments.len) return &.{};
            const argument = arguments[path.input_index].value;
            var value = (if (context) |cache| try cache.pointee(path.input_index) else try self.localPointeeEffect(function_id, argument)) orelse
                (if (context) |cache| try cache.effect(path.input_index) else try self.inferExpression(function_id, argument));
            for (path.projections) |projection| value = try self.projectValueEffect(value, projection);
            for (value.domain_values) |mapped| if (mapped.domain_index == domain_index) {
                var sources = std.array_list.Managed(facts.InputPath).init(self.allocator);
                for (mapped.value.input_generation_dependencies) |source| try appendInputPath(&sources, source);
                for (mapped.value.input_domains) |source| try appendInputPath(&sources, .{ .input_index = source.path.input_index, .projections = source.path.projections, .storage_domain = source.domain_index });
                return sources.toOwnedSlice();
            };
            var receiver = path;
            receiver.storage_domain = null;
            const paths = try self.substituteInputPathInContext(function_id, receiver, arguments, override, .validity, context);
            const result = try self.allocator.dupe(facts.InputPath, paths);
            for (result) |*source| source.storage_domain = domain_index;
            return result;
        }
        return self.substituteInputPathInContext(function_id, path, arguments, override, .validity, context);
    }

    const InputPathPurpose = enum { validity, place };

    fn pathReachesReferent(self: *Infer, initial: graph_mod.GlobalTypeId, projections: []const facts.Projection) bool {
        var ty = initial;
        if (self.graph.semanticType(ty) == .pointer) return true;
        for (projections) |projection| {
            if (projection == .dereference) return self.graph.semanticType(ty) == .pointer;
            ty = @import("value_shape.zig").projectedType(self.graph, ty, projection) orelse return false;
        }
        return false;
    }

    fn projectEffectInputPaths(self: *Infer, function_id: graph_mod.GlobalFunctionId, initial: facts.ValueEffect, projections: []const facts.Projection, purpose: InputPathPurpose) ![]const facts.InputPath {
        var effect = initial;
        for (projections, 0..) |projection, projection_index| {
            if (purpose == .place and projection == .dereference) {
                // A symbolic receiver field can already name a caller's
                // pointer input referent. Only references stored inside
                // that referent need another dereference coordinate.
                var sources = try self.opaqueGenerationSourcePaths(effect);
                var referents = std.array_list.Managed(facts.InputPath).init(self.allocator);
                for (sources) |source| {
                    const ty = self.inputPathType(function_id, source) orelse continue;
                    try appendInputPath(&referents, if (self.graph.semanticType(ty) == .pointer)
                        .{ .input_index = source.input_index, .projections = try self.appendProjection(source.projections, .dereference) }
                    else
                        source);
                }
                sources = try referents.toOwnedSlice();
                for (projections[projection_index + 1 ..]) |remaining| sources = try self.projectInputPaths(sources, remaining);
                return sources;
            }
            effect = try self.projectValueEffect(effect, projection);
        }
        return self.opaqueGenerationSourcePaths(effect);
    }

    fn substituteInputPath(
        self: *Infer,
        function_id: graph_mod.GlobalFunctionId,
        path: facts.InputPath,
        arguments: []const graph_mod.ValueField,
        override: ?SymbolicInputOverride,
        purpose: InputPathPurpose,
    ) ![]const facts.InputPath {
        return self.substituteInputPathInContext(function_id, path, arguments, override, purpose, null);
    }

    fn substituteInputPathInContext(
        self: *Infer,
        function_id: graph_mod.GlobalFunctionId,
        path: facts.InputPath,
        arguments: []const graph_mod.ValueField,
        override: ?SymbolicInputOverride,
        purpose: InputPathPurpose,
        context: ?*SubstitutionContext,
    ) ![]const facts.InputPath {
        if (path.input_index >= arguments.len) return &.{};
        if (override) |symbolic| if (symbolic.input_index == path.input_index) {
            if (path.projections.len == 0) return &.{};
            return self.projectEffectInputPaths(function_id, symbolic.effect, path.projections, purpose);
        };

        const argument = arguments[path.input_index].value;
        var direct = if (purpose == .place)
            try self.inferPointeePaths(function_id, argument)
        else if (context) |cache| try cache.paths(path.input_index) else try self.inferInputPaths(function_id, argument);
        if (direct.len != 0) {
            for (path.projections) |projection| direct = try self.projectInputPaths(direct, projection);
            return direct;
        }

        // A local by-value argument has its own place. Its borrowed lifetime
        // dependencies can require caller inputs to remain live, but cannot
        // identify caller places changed or consumed by the callee. Pointer
        // arguments may still carry the provenance of a caller's place.
        if (purpose == .place) {
            const ty = self.graph.node(argument).ty orelse return &.{};
            if (!self.pathReachesReferent(ty, path.projections)) return &.{};
        }

        const effect = if (context) |cache| try cache.effect(path.input_index) else try self.inferExpression(function_id, argument);
        return self.projectEffectInputPaths(function_id, effect, path.projections, purpose);
    }

    // Unlike storage paths, observation routes explicitly load each reference.
    fn substituteReferenceObservationPath(self: *Infer, function: graph_mod.GlobalFunctionId, source: facts.InputPath, arguments: []const graph_mod.ValueField, override: ?SymbolicInputOverride) ![]const facts.InputPath {
        if (source.storage_domain != null or source.input_index >= arguments.len) return &.{};
        if (override) |replacement| if (replacement.input_index == source.input_index) return &.{};
        const paths = try self.inferInputPaths(function, arguments[source.input_index].value);
        var result: std.ArrayList(facts.InputPath) = .empty;
        const signature = self.graph.function(function);
        for (paths) |path| {
            if (path.storage_domain != null or path.input_index >= signature.input.len) continue;
            const input = self.graph.fields.items[signature.input.start + path.input_index].ty;
            const selected = @import("access_bounds.zig").selectedType(self.graph, signature, path) catch continue;
            var route: std.ArrayList(facts.Projection) = .empty;
            if (self.graph.semanticType(input) == .pointer and (path.projections.len == 0 or path.projections[0] != .dereference))
                try route.append(self.allocator, .dereference);
            try route.appendSlice(self.allocator, path.projections);
            const consumed = source.projections.len != 0 and source.projections[0] == .dereference and self.graph.semanticType(selected.ty) != .pointer;
            try route.appendSlice(self.allocator, source.projections[if (consumed) @as(usize, 1) else 0..]);
            try result.append(self.allocator, .{ .input_index = path.input_index, .projections = try route.toOwnedSlice(self.allocator) });
        }
        return result.toOwnedSlice(self.allocator);
    }

    fn inferAutoDeinitRequiredLiveInputs(
        self: *Infer,
        function_id: graph_mod.GlobalFunctionId,
        auto_id: graph_mod.GlobalAutoDeinitId,
        required: *std.array_list.Managed(facts.InputPath),
    ) !void {
        if (self.cleanup) |active| if (!active.roots.contains(auto_id)) return;
        const cleanup = self.graph.auto_deinits.items[@intFromEnum(auto_id)];
        const binding_effect = if (cleanup.targetNode()) |target| try self.inferExpression(function_id, target) else if (self.bindings.get(cleanup.ownerBinding().?)) |effect| effect.* else null;

        if (cleanup.input) |input| {
            if (cleanup.storage == .indirect) {
                // The captured cleanup flag guards the receiver's old value.
                // Vacant destination storage is legal; auxiliary capabilities
                // still have their ordinary entry-liveness requirements.
                if (self.structArguments(input)) |arguments| for (arguments, 0..) |argument, index| {
                    if (index != cleanup.self_field_index) try self.inferRequiredLiveInputsNode(function_id, argument.value, required);
                };
            } else try self.inferRequiredLiveInputsNode(function_id, input, required);
            if (cleanup.deinit_fn) |deinit_fn| {
                if (self.engine.summaryFor(deinit_fn)) |summary| {
                    if (self.access_sink != null) try self.composeAccesses(function_id, summary, input, if (binding_effect) |effect| .{ .input_index = cleanup.self_field_index, .effect = effect } else null, deinit_fn);
                    for (self.requiredInputPaths(summary)) |path| {
                        if (cleanup.storage == .indirect and path.input_index == cleanup.self_field_index) continue;
                        try self.substituteRequiredLiveInputsWithOverride(
                            function_id,
                            &.{path},
                            input,
                            required,
                            if (binding_effect) |effect| .{ .input_index = cleanup.self_field_index, .effect = effect } else null,
                        );
                    }
                }
            }
        }
        if (binding_effect) |effect|
            try self.inferAutoDeinitFieldRequiredLiveInputs(function_id, cleanup.fields, effect, required, cleanup.storage == .indirect);
    }

    fn inferAutoDeinitFieldRequiredLiveInputs(
        self: *Infer,
        function_id: graph_mod.GlobalFunctionId,
        fields_range: primitives.Range(graph_mod.GlobalAutoDeinitFieldId),
        parent_effect: facts.ValueEffect,
        required: *std.array_list.Managed(facts.InputPath),
        guarded_receiver: bool,
    ) !void {
        for (self.graph.auto_deinit_fields.items[fields_range.start..][0..fields_range.len], 0..) |field, index| {
            if (self.cleanup) |active| if (!active.fields.contains(@enumFromInt(fields_range.start + @as(u32, @intCast(index))))) continue;
            if (field.is_variant) if (parent_effect.known_choice_variant) |active| {
                if (active != field.field_index) continue;
            };
            if (field.repeat_count == 0) continue;
            const field_effect = try self.projectValueEffect(parent_effect, if (field.repeat_count != null)
                .dynamic_index
            else if (field.is_variant)
                .{ .variant = field.field_index }
            else
                .{ .field = field.field_index });
            if (field.input) |input| {
                if (guarded_receiver) {
                    if (self.structArguments(input)) |arguments| for (arguments, 0..) |argument, input_index| {
                        if (input_index != field.self_field_index) try self.inferRequiredLiveInputsNode(function_id, argument.value, required);
                    };
                } else try self.inferRequiredLiveInputsNode(function_id, input, required);
                if (field.deinit_fn) |deinit_fn| {
                    if (self.engine.summaryFor(deinit_fn)) |summary| {
                        if (self.access_sink != null) try self.composeAccesses(function_id, summary, input, .{ .input_index = field.self_field_index, .effect = field_effect }, deinit_fn);
                        for (self.requiredInputPaths(summary)) |path| {
                            if (guarded_receiver and path.input_index == field.self_field_index) continue;
                            try self.substituteRequiredLiveInputsWithOverride(
                                function_id,
                                &.{path},
                                input,
                                required,
                                .{ .input_index = field.self_field_index, .effect = field_effect },
                            );
                        }
                    }
                }
            }
            try self.inferAutoDeinitFieldRequiredLiveInputs(function_id, field.fields, field_effect, required, guarded_receiver);
        }
    }

    fn inferExpression(
        self: *Infer,
        function_id: graph_mod.GlobalFunctionId,
        node_id: graph_mod.GlobalNodeId,
    ) anyerror!facts.ValueEffect {
        if (self.evaluated_values) |evaluated| if (evaluated.get(node_id)) |entry| return entry.value;
        return self.inferCurrentExpression(function_id, node_id);
    }

    fn inferCurrentExpression(self: *Infer, function_id: graph_mod.GlobalFunctionId, node_id: graph_mod.GlobalNodeId) anyerror!facts.ValueEffect {
        const node = self.graph.node(node_id);
        return switch (node.content) {
            .value_sequence, .replacement => |block| blk: {
                // A sequence may introduce lexical owners before its result.
                // Infer their values before projecting that result, preserving
                // borrowed and owned provenance through temporary bindings.
                var result: facts.ValueEffect = .{};
                try self.inferBlockWithResult(function_id, block, null, &result);
                break :blk result;
            },
            .binding_use => |binding| if (self.inputIndex(function_id, binding)) |index| blk: {
                var effect = try self.inputValueEffect(index, &.{});
                effect.input_backing_observation = .{ .input_index = index };
                const ty = self.graph.semanticType(self.graph.binding(binding).ty);
                if (ty == .virtual or ty == .array or types.fields(self.graph, self.graph.binding(binding).ty) != null or
                    types.variants(self.graph, self.graph.binding(binding).ty) != null)
                    effect.virtual_receiver_input = .{ .input_index = index };
                break :blk effect;
            } else if (self.bindings.get(binding)) |effect| effect.* else .{},
            .move_value => |value| try self.withOwnershipTransfer(try self.inferExpression(function_id, value)),
            .denied_implicit_copy => |value| try self.inferExpression(function_id, value),
            .address_of => |value| blk: {
                const addressed = self.graph.node(value).content;
                if (addressed == .binding_use and @import("transfer_evidence.zig").isImmutableModuleScalar(self.graph, addressed.binding_use)) {
                    const ty = self.graph.resolvedSemanticType(node.ty orelse break :blk .{}) orelse break :blk .{};
                    if (ty == .pointer and ty.pointer.mutability == .read_only)
                        break :blk .{ .static_reference = @intFromEnum(addressed.binding_use) };
                }
                if (self.graph.node(value).content == .array_index) {
                    const index = self.graph.node(value).content.array_index;
                    // Borrow the array pointer's backing lifetime, not the
                    // loaded array contents. A derived element is not the
                    // whole referent and does not inherit its ownership.
                    const base = self.graph.node(index.array_ptr).content;
                    const pointer = if (base == .dereference) base.dereference.pointer else index.array_ptr;
                    var effect = try self.validityOnlyEffect(try self.inferExpression(function_id, pointer));
                    const source = self.graph.node(pointer).content;
                    if (types.arrayElement(self.graph, index.array_type) != null and
                        source == .binding_use and self.graph.binding(source.binding_use).mutability == .constant)
                    {
                        if (self.inputIndex(function_id, source.binding_use)) |input| {
                            // Bounds checking confines the result to this
                            // input array even when the index is dynamic.
                            const projection: facts.Projection = if (self.staticIndex(index.index)) |element|
                                .{ .static_index = element }
                            else
                                .dynamic_index;
                            const projections = try self.allocator.dupe(facts.Projection, &.{projection});
                            effect.input_places = try self.oneInputPath(input, projections);
                        }
                    }
                    break :blk effect;
                }
                break :blk .{ .input_places = try self.inferInputPaths(function_id, value) };
            },
            .dereference => |value| try self.inferOpaqueRead(
                function_id,
                node_id,
                value.pointer,
                null,
                try self.inferExpression(function_id, value.pointer),
            ),
            .struct_value_literal => |literal| try self.inferAggregate(function_id, node_id, literal.fields),
            .list_literal => |literal| try self.inferElements(function_id, literal.elements),
            .array_literal => |literal| try self.inferElements(function_id, literal.elements),
            .choice_literal => |literal| try self.choiceValueEffect(
                self.variantIndex(literal.choice_type, literal.variant) orelse 0,
                if (literal.payload) |payload| try self.inferExpression(function_id, payload) else .{},
            ),
            .struct_field_access => |access| try self.inferOpaqueReadFromSyntax(
                function_id,
                node_id,
                try self.projectValueEffect(try self.inferExpression(function_id, access.value), .{ .field = access.field_index }),
            ),
            .choice_payload_access => |access| blk: {
                const choice = try self.inferExpression(function_id, access.value);
                const variant_index = self.variantIndex(self.graph.node(access.value).ty orelse break :blk .{}, access.variant) orelse break :blk .{};
                const payload = try self.projectValueEffect(choice, .{ .variant = variant_index });
                break :blk try self.inferOpaqueReadFromSyntax(function_id, node_id, payload);
            },
            .array_index => |index| blk: {
                const projection: facts.Projection = if (self.staticIndex(index.index)) |value| .{ .static_index = value } else .dynamic_index;
                const array = try self.inferExpression(function_id, index.array_ptr);
                break :blk try self.inferOpaqueRead(
                    function_id,
                    node_id,
                    index.array_ptr,
                    projection,
                    try self.projectArrayEffect(array, index.array_ptr, projection),
                );
            },
            .explicit_cast => |cast| if (self.graph.types.items[@intFromEnum(cast.target_type)] == .pointer)
                try self.inferExpression(function_id, cast.value)
            else
                .{},

            .function_call => |call| blk: {
                if (call.callee_value) |value| _ = try self.inferExpression(function_id, value);
                break :blk try self.inferCall(function_id, node_id, call.callee, call.input);
            },
            .virtualize => |virtualize_id| try self.inferVirtualize(function_id, virtualize_id),
            .virtual_call => |virtual_call_id| try self.inferVirtualCall(function_id, node_id, virtual_call_id),
            .error_propagation => |id| blk: {
                const propagation = self.graph.error_propagations.items[@intFromEnum(id)];
                break :blk try self.error_success_effect(function_id, propagation.errable_value, propagation.ok_variant, propagation.ok_value_field_index);
            },
            .nullable_unwrap_or => |unwrap_id| blk: {
                const unwrap = self.graph.nullable_unwraps.items[@intFromEnum(unwrap_id)];
                break :blk try self.joinStorageAlternatives(
                    node.ty,
                    try self.inferExpression(function_id, unwrap.nullable_value),
                    try self.inferExpression(function_id, unwrap.fallback_value),
                );
            },
            else => .{},
        };
    }

    // Match codegen's success projection. Only the selected payload reaches
    // the continuation; its ownership moves with it across summary boundaries.
    fn error_success_effect(
        self: *Infer,
        function: graph_mod.GlobalFunctionId,
        errable: graph_mod.GlobalNodeId,
        ok_variant: graph_mod.GlobalVariantId,
        value_field: ?u32,
    ) !facts.ValueEffect {
        const ty = self.graph.node(errable).ty orelse return .{};
        const index = self.variantIndex(ty, ok_variant) orelse return .{};
        var success = try self.projectValueEffect(try self.inferExpression(function, errable), .{ .variant = index });
        if (value_field) |field| success = try self.projectValueEffect(success, .{ .field = field });
        return self.withOwnershipTransfer(success);
    }

    fn inferCall(
        self: *Infer,
        function_id: graph_mod.GlobalFunctionId,
        call_node: graph_mod.GlobalNodeId,
        callee: graph_mod.GlobalFunctionId,
        input: graph_mod.GlobalNodeId,
    ) !facts.ValueEffect {
        const callee_function = self.graph.function(callee);
        const arguments = self.structArguments(input) orelse return .{};
        if (callee_function.safety_primitive == .execution_lend or callee_function.safety_primitive == .execution_transfer) {
            if (arguments.len == 0) return .{};
            const input_type = self.graph.node(arguments[0].value).ty orelse return .{};
            const inputs = try self.allocator.create(facts.ValueEffect);
            inputs.* = try self.inferExpression(function_id, arguments[0].value);
            const executions = try self.allocator.alloc(facts.FreshExecution, 1);
            const transfers = callee_function.safety_primitive == .execution_transfer;
            const worker = if (transfers) executionTransferWorker(self.graph, callee) else null;
            const summary = if (worker) |id| self.engine.summaryFor(id) else null;
            executions[0] = .{
                .source = self.freshSource(call_node, 0),
                .inputs = inputs,
                .input_type = @intFromEnum(input_type),
                .transfers_custody = transfers,
                .result = if (summary) |checked| executionResult(self.graph, worker.?, checked) else .unavailable,
            };
            return .{ .fresh_executions = executions, .fresh_cleanup_obligation = true };
        }
        if (callee_function.safety_primitive == .bind_task_output) {
            if (arguments.len != 2) return .{};
            var result = try self.inferExpression(function_id, arguments[0].value);
            const node = self.graph.node(arguments[1].value).content;
            if (node != .address_of) return result;
            const receipt = try self.inferExpression(function_id, node.address_of);
            if (receipt.fresh_executions.len != 1) return result;
            const execution = receipt.fresh_executions[0];

            // The worker certifies the whole move. Cleanup only consumes
            // the current descriptor facts at the selected projection.
            // The submitted value itself can contain local replacements.
            const staged = try self.allocator.create(facts.ValueEffect);
            staged.* = switch (execution.result) {
                .unavailable => return result,
                .forwarded_input => |selected| try self.projectStagedOutput(execution.inputs.*, .{ .field = selected }),
                .updated_input => |output| blk: {
                    const layout = types.fields(self.graph, @enumFromInt(execution.input_type)) orelse return result;
                    const entries = try self.allocator.alloc(ArgumentFacts, layout.len);
                    defer self.allocator.free(entries);
                    @memset(entries, .{});
                    var context: SubstitutionContext = .{
                        .infer = self,
                        .function = function_id,
                        .arguments = &.{},
                        .entries = entries,
                        .snapshot = execution.inputs.*,
                    };
                    break :blk try self.substituteOutputInContext(output.*, null, &context);
                },
            };
            result.staged_output = staged;
            return result;
        }
        if (callee_function.safety_primitive == .recover_task_output_evidence) {
            if (arguments.len != 2) return .{};
            var value = try self.inferExpression(function_id, arguments[0].value);
            value.task_output = if (try self.transferArgumentPath(function_id, .{ .input_index = 1, .projections = &.{.dereference} }, arguments[1].value)) |receipt|
                try self.taskOutputSelection(.{ .receipt = receipt })
            else
                null;

            return value;
        }
        if (callee_function.safety_primitive == .execution_complete) return .{};
        if (callee_function.safety_primitive == .execution_input) {
            if (arguments.len < 2) return .{};
            return self.validityOnlyEffect(try self.inferExpression(function_id, arguments[1].value));
        }
        if (callee_function.safety_primitive != .none) {
            const effect = if (self.isZeroReferenceOffset(callee_function, arguments))
                try self.inputValueEffect(0, &.{})
            else
                try self.primitiveValueEffect(callee_function.safety_primitive, self.freshSource(call_node, 0), callee);
            return self.substituteOutput(function_id, effect, arguments);
        }
        const summary = self.engine.summaryFor(callee) orelse return .{};
        var outputs = summary.outputs;
        var selected: ?facts.ChoiceConditions = null;
        for (summary.guarded_effects) |guarded| {
            if (guarded.conditions.impossible) continue;
            var established = true;
            for (guarded.conditions.terms) |condition| {
                if (condition.subject != .entry_input or condition.projections.len != 0 or condition.index >= arguments.len) {
                    established = false;
                    break;
                }
                var node = arguments[condition.index].value;
                while (self.graph.node(node).content == .denied_implicit_copy) node = self.graph.node(node).content.denied_implicit_copy;
                const literal = switch (self.graph.node(node).content) {
                    .choice_literal => |value| value,
                    else => {
                        established = false;
                        break;
                    },
                };
                if (self.variantIndex(literal.choice_type, literal.variant) != condition.variant_index) {
                    established = false;
                    break;
                }
            }
            if (established and (selected == null or guarded.conditions.implies(selected.?))) {
                outputs = guarded.effects.outputs;
                selected = guarded.conditions;
            }
        }
        return self.captureCallPhases(function_id, call_node, try self.substitute_summary_outputs(function_id, outputs, arguments, call_node), self.captureArgumentsMayPromote(arguments));
    }

    fn substitute_summary_outputs(self: *Infer, function: graph_mod.GlobalFunctionId, outputs: []const facts.ValueEffect, arguments: []const graph_mod.ValueField, call_node: graph_mod.GlobalNodeId) !facts.ValueEffect {
        if (outputs.len == 0) return .{};
        if (outputs.len == 1) return self.rebaseFreshSources(try self.substituteOutput(function, outputs[0], arguments), call_node);
        var buffer: [4]ArgumentFacts = undefined;
        var context = try SubstitutionContext.init(self, function, arguments, &buffer);
        defer context.deinit(&buffer);
        const fields = try self.allocator.alloc(facts.OutputFieldEffect, outputs.len);
        var aggregate: facts.ValueEffect = .{};
        for (outputs, 0..) |output, index| {
            const value = try self.allocator.create(facts.ValueEffect);
            value.* = try self.substituteOutputInContext(output, null, &context);
            fields[index] = .{ .index = @intCast(index), .value = value };
            aggregate = try self.mergeValueEffects(aggregate, value.*);
        }
        aggregate.fields = fields;
        aggregate.explicit_dependency = false;
        aggregate.variants = &.{};
        aggregate.known_choice_variant = null;
        return self.rebaseFreshSources(aggregate, call_node);
    }

    fn arrayStorageTargets(self: *Infer, node: graph_mod.GlobalNodeId) ![]const graph_mod.GlobalNodeId {
        if (self.graph.node(node).ty) |ty| if (types.arrayElement(self.graph, ty) != null)
            return self.allocator.dupe(graph_mod.GlobalNodeId, &.{node});
        return self.localAddressTargets(node);
    }

    fn hasOutputDestination(self: *Infer, function: graph_mod.GlobalFunctionId, targets: []const graph_mod.GlobalNodeId, outputs: ?[]facts.ValueEffect) anyerror!bool {
        if (outputs == null) return false;
        for (targets) |target| switch (self.graph.node(target).content) {
            .binding_use => |binding| if (self.outputIndex(function, binding) != null) return true,
            .struct_field_access => |field| if (try self.hasOutputDestination(function, &.{field.value}, outputs)) return true,
            .array_index => |index| if (try self.hasOutputDestination(function, try self.arrayStorageTargets(index.array_ptr), outputs)) return true,
            .dereference => |read| if (try self.hasOutputDestination(function, try self.localAddressTargets(read.pointer), outputs)) return true,
            else => {},
        };
        return false;
    }

    const DestinationEffects = enum { outputs, locals_and_outputs };

    fn storeSelectedValueEffect(self: *Infer, function: graph_mod.GlobalFunctionId, target: graph_mod.GlobalNodeId, path: []const facts.Projection, value: facts.ValueEffect, outputs: ?[]facts.ValueEffect, scope: DestinationEffects) anyerror!void {
        switch (self.graph.node(target).content) {
            .binding_use => |binding| {
                // Effects through inputs have their own caller-relative flow.
                // This path describes local slots, including output storage.
                if (self.inputIndex(function, binding) != null) return;
                if (self.outputIndex(function, binding)) |index| {
                    if (outputs) |values| values[index] = try self.storeEffectProjection(values[index], path, value);
                } else if (scope == .locals_and_outputs) {
                    const previous: facts.ValueEffect = if (self.bindings.get(binding)) |effect| effect.* else .{};
                    const updated = try self.storeEffectProjection(previous, path, value);
                    try self.bindings.put(binding, try self.bindingEffect(updated));
                    if (path.len == 0) try self.place_bindings.put(binding, try self.opaqueGenerationSourcePaths(updated));
                }
            },
            .struct_field_access => |field| {
                const nested = try self.allocator.alloc(facts.Projection, path.len + 1);
                nested[0] = .{ .field = field.field_index };
                @memcpy(nested[1..], path);
                try self.storeSelectedValueEffect(function, field.value, nested, value, outputs, scope);
            },
            .array_index => |index| {
                const targets = try self.arrayStorageTargets(index.array_ptr);
                const nested = try self.allocator.alloc(facts.Projection, path.len + 1);
                nested[0] = if (self.staticIndex(index.index)) |ordinal| .{ .static_index = ordinal } else .dynamic_index;
                @memcpy(nested[1..], path);
                for (targets) |place| try self.storeSelectedValueEffect(function, place, nested, value, outputs, scope);
            },
            .dereference => |read| {
                for (try self.localAddressTargets(read.pointer)) |place|
                    try self.storeSelectedValueEffect(function, place, path, value, outputs, scope);
            },
            .address_of => |place| try self.storeSelectedValueEffect(function, place, path, value, outputs, scope),
            else => {},
        }
    }

    fn storeEffectProjection(self: *Infer, previous: facts.ValueEffect, projections: []const facts.Projection, value: facts.ValueEffect) anyerror!facts.ValueEffect {
        if (projections.len == 0) return value;
        const index: u32 = switch (projections[0]) {
            .field => |index| index,
            .static_index => |index| std.math.cast(u32, index) orelse return self.mergeValueEffects(previous, value),
            else => return self.mergeValueEffects(previous, value),
        };
        var fields = std.array_list.Managed(facts.OutputFieldEffect).init(self.allocator);
        var found = false;
        for (previous.fields) |field| {
            var updated = field;
            if (field.index == index) {
                const child = try self.allocator.create(facts.ValueEffect);
                child.* = try self.storeEffectProjection(field.value.*, projections[1..], value);
                updated.value = child;
                found = true;
            }
            try fields.append(updated);
        }
        if (!found) {
            const child = try self.allocator.create(facts.ValueEffect);
            // A sparse effect may describe every field through an input
            // projection. Materializing one nested replacement must retain
            // the inherited facts for siblings in that same subobject.
            const inherited = if (projections.len > 1) try self.projectValueEffect(previous, projections[0]) else facts.ValueEffect{};
            child.* = try self.storeEffectProjection(inherited, projections[1..], value);
            try fields.append(.{ .index = index, .value = child });
        }
        // Projected writes do not discard whole-value ownership or facts
        // supplied by a previously selected aggregate-producing operation.
        var result = previous;
        result.task_output = null;
        result.staged_output = null;
        if (previous.fields_are_updates or projectedUpdateBase(previous) != null) {
            // The base describes the original owner. Replacement dependencies
            // belong to their respective fields, even when a child is itself
            // a projection of that same input.
            result.fields = try fields.toOwnedSlice();
            result.fields_are_updates = true;
            result.virtual_receiver_input = null;
            return result;
        }
        result.fields = &.{};
        for (fields.items) |field| {
            result = try self.mergeValueEffects(result, field.value.*);
            result.variants = &.{};
            result.known_choice_variant = null;
        }
        result.fields = try fields.toOwnedSlice();
        result.explicit_dependency = previous.explicit_dependency;
        result.owns_fresh_backing = previous.owns_fresh_backing and result.fresh_owned_roots.len == 1;
        return result;
    }

    fn mergeCaptureObligations(self: *Infer, summary: *facts.SafetySummary) anyerror!void {
        if (self.extra_capture_observations.items.len == 0 and self.extra_capture_conflicts.items.len == 0) return;
        var observations = std.array_list.Managed(facts.InputPath).init(self.allocator);
        try observations.appendSlice(summary.storage_observations);
        for (self.extra_capture_observations.items) |path| try appendInputPath(&observations, path);
        summary.storage_observations = try observations.toOwnedSlice();
        var conflicts = std.array_list.Managed(facts.StorageObservationConflict).init(self.allocator);
        try conflicts.appendSlice(summary.storage_observation_conflicts);
        for (self.extra_capture_conflicts.items) |conflict| {
            var found = false;
            for (conflicts.items) |existing| if (existing.kind == conflict.kind and existing.captures_reachable == conflict.captures_reachable and self.inputPathEqual(existing.incompatible, conflict.incompatible) and self.inputPathEqual(existing.observed, conflict.observed)) {
                found = true;
                break;
            };
            if (!found) try conflicts.append(conflict);
        }
        summary.storage_observation_conflicts = try conflicts.toOwnedSlice();
        if (summary.guarded_effects.len != 0) {
            const guards = try self.allocator.dupe(facts.GuardedSafetyEffects, summary.guarded_effects);
            for (guards) |*guard| {
                const effects = try self.allocator.create(facts.SafetySummary);
                effects.* = guard.effects.*;
                try self.mergeCaptureObligations(effects);
                guard.effects = effects;
            }
            summary.guarded_effects = guards;
        }
    }

    fn recordCaptureWriteConflict(self: *Infer, observed: facts.InputPath, written: facts.InputPath) !void {
        const conflict: facts.StorageObservationConflict = .{ .incompatible = written, .observed = observed, .captures_reachable = true };
        for (self.extra_capture_conflicts.items) |existing| if (existing.captures_reachable and self.inputPathEqual(existing.incompatible, written) and self.inputPathEqual(existing.observed, observed)) return;
        try self.extra_capture_conflicts.append(conflict);
    }

    fn recordCaptureLaterWrites(self: *Infer, function: graph_mod.GlobalFunctionId, observed: facts.InputPath, events: []const graph_mod.GlobalNodeId) anyerror!void {
        try appendInputPath(&self.extra_capture_observations, observed);
        for (events) |node| switch (self.graph.node(node).content) {
            inline .pointer_assignment, .struct_field_store => |write| {
                const pointer = if (@hasField(@TypeOf(write), "pointer")) write.pointer else write.struct_ptr;
                var destination = (try self.captureStablePlace(function, pointer, 0)) orelse continue;
                if (@hasField(@TypeOf(write), "field_index")) destination.projections = try self.appendProjection(destination.projections, .{ .field = write.field_index });
                try self.recordCaptureWriteConflict(observed, destination);
            },
            .function_call => |call| {
                const summary = self.engine.summaryFor(call.callee) orelse continue;
                const arguments = self.structArguments(call.input) orelse continue;
                for (summary.input_post_states) |post| {
                    if (post.target.input_index >= arguments.len) continue;
                    const input = self.captureStableInput(function, arguments[post.target.input_index].value, 0) orelse continue;
                    try self.recordCaptureWriteConflict(observed, .{ .input_index = input, .projections = post.target.projections, .storage_domain = post.target.storage_domain });
                }
            },
            .auto_deinit_binding => |id| {
                if (self.cleanup) |active| if (!active.roots.contains(id)) continue;
                const cleanup = self.graph.auto_deinits.items[@intFromEnum(id)];
                if (cleanup.targetNode()) |target_node| {
                    const target = self.captureCleanupTarget(function, target_node, 0);
                    if (target == .input) try self.recordCaptureWriteConflict(observed, .{ .input_index = target.input });
                }
                if (cleanup.deinit_fn) |callee| if (cleanup.input) |input_node| {
                    const summary = self.engine.summaryFor(callee) orelse continue;
                    const arguments = self.structArguments(input_node) orelse continue;
                    for (summary.input_post_states) |post| {
                        if (post.target.input_index == cleanup.self_field_index or post.target.input_index >= arguments.len) continue;
                        const input = self.captureStableInput(function, arguments[post.target.input_index].value, 0) orelse continue;
                        try self.recordCaptureWriteConflict(observed, .{ .input_index = input, .projections = post.target.projections, .storage_domain = post.target.storage_domain });
                    }
                };
            },
            else => {},
        };
    }

    fn captureEffectSources(self: *Infer, effect: facts.ValueEffect, sources: *std.array_list.Managed(facts.InputPath), depth: usize) anyerror!bool {
        if (depth > 32) return false;
        for (effect.input_dependencies) |dependency| try appendInputPath(sources, dependency.path);
        inline for (.{ "input_places", "input_place_values", "input_generation_dependencies", "input_receiver_values", "input_owned_roots", "opaque_generation_dependencies", "opaque_storage_dependencies" }) |field| {
            for (@field(effect, field)) |path| try appendInputPath(sources, path);
        }
        for (effect.input_captured_storages) |capture| try appendInputPath(sources, capture.path);
        for (effect.input_domains) |domain| try appendInputPath(sources, domain.path);
        for (effect.fields) |field| if (!try self.captureEffectSources(field.value.*, sources, depth + 1)) return false;
        for (effect.variants) |variant| if (!try self.captureEffectSources(variant.value.*, sources, depth + 1)) return false;
        for (effect.domain_values) |domain| {
            if (!try self.captureEffectSources(domain.value.*, sources, depth + 1)) return false;
            if (domain.required_reads) |reads| if (!try self.captureEffectSources(reads.*, sources, depth + 1)) return false;
        }
        return true;
    }

    const CaptureOrigin = union(enum) { call: graph_mod.GlobalNodeId, virtualize: graph_mod.GlobalVirtualizeId };

    // This bounded proof uses original execution events, never the final value
    // assigned to a binding. Unsupported control flow keeps entry captures and
    // makes inherited post captures stale rather than guessing a generation.
    fn captureArgumentsMayPromote(self: *Infer, arguments: []const graph_mod.ValueField) bool {
        for (arguments) |argument| {
            const ty = self.graph.node(argument.value).ty orelse return false;
            const semantic = self.graph.semanticType(ty);
            if (self.captureTypeContainsVirtual(if (semantic == .pointer) semantic.pointer.child else ty, 0)) return false;
        }
        return true;
    }

    fn captureCallPhases(self: *Infer, function: graph_mod.GlobalFunctionId, call: ?graph_mod.GlobalNodeId, effect: facts.ValueEffect, may_promote_entry: bool) anyerror!facts.ValueEffect {
        var result = effect;
        if (effect.input_captured_storages.len != 0) {
            const captures = try self.allocator.dupe(facts.CapturedStorage, effect.input_captured_storages);
            for (captures) |*capture| {
                if (capture.phase == .entry and !may_promote_entry) continue;
                if (call) |origin| {
                    capture.phase = try self.captureEventPhase(function, .{ .call = origin }, capture.*);
                } else if (capture.phase == .post) {
                    capture.phase = .stale;
                }
            }
            result.input_captured_storages = captures;
        }
        if (effect.fields.len != 0) {
            const fields = try self.allocator.dupe(facts.OutputFieldEffect, effect.fields);
            for (fields) |*field| {
                const value = try self.allocator.create(facts.ValueEffect);
                value.* = try self.captureCallPhases(function, call, field.value.*, may_promote_entry);
                field.value = value;
            }
            result.fields = fields;
        }
        if (effect.variants.len != 0) {
            const variants = try self.allocator.dupe(facts.OutputVariantEffect, effect.variants);
            for (variants) |*variant| {
                const value = try self.allocator.create(facts.ValueEffect);
                value.* = try self.captureCallPhases(function, call, variant.value.*, may_promote_entry);
                variant.value = value;
            }
            result.variants = variants;
        }
        if (effect.domain_values.len != 0) {
            const domains = try self.allocator.dupe(facts.OutputDomainEffect, effect.domain_values);
            for (domains) |*domain| {
                const value = try self.allocator.create(facts.ValueEffect);
                value.* = try self.captureCallPhases(function, call, domain.value.*, may_promote_entry);
                domain.value = value;
                if (domain.required_reads) |reads| {
                    const mapped_reads = try self.allocator.create(facts.ValueEffect);
                    mapped_reads.* = try self.captureCallPhases(function, call, reads.*, may_promote_entry);
                    domain.required_reads = mapped_reads;
                }
            }
            result.domain_values = domains;
        }
        return result;
    }

    fn captureTypeContainsVirtual(self: *Infer, ty: graph_mod.GlobalTypeId, depth: usize) bool {
        if (depth > 32) return true;
        return switch (self.graph.resolvedSemanticType(ty) orelse return true) {
            .virtual => true,
            .pointer => |pointer| self.captureTypeContainsVirtual(pointer.child, depth + 1),
            .array => |array| self.captureTypeContainsVirtual(array.element, depth + 1),
            .nullable => |child| self.captureTypeContainsVirtual(child, depth + 1),
            .inferred_errable => |value| self.captureTypeContainsVirtual(value.child, depth + 1),
            .structural, .nominal, .generic => blk: {
                const fields = types.fields(self.graph, ty) orelse break :blk true;
                for (self.graph.fields.items[fields.start..][0..fields.len]) |field| if (self.captureTypeContainsVirtual(field.ty, depth + 1)) break :blk true;
                break :blk false;
            },
            .structural_choice, .inferred_choice => blk: {
                const variants = types.variants(self.graph, ty) orelse break :blk true;
                for (self.graph.variants.items[variants.start..][0..variants.len]) |variant| if (variant.payload_type) |payload| if (self.captureTypeContainsVirtual(payload, depth + 1)) break :blk true;
                break :blk false;
            },
            .builtin, .definition => false,
        };
    }

    fn captureStablePlace(self: *Infer, function: graph_mod.GlobalFunctionId, node: graph_mod.GlobalNodeId, depth: usize) anyerror!?facts.InputPath {
        if (depth > 32) return null;
        return switch (self.graph.node(node).content) {
            .binding_use => |binding| if (self.inputIndex(function, binding)) |input| .{ .input_index = input } else blk: {
                const record = self.graph.binding(binding);
                if (record.mutability != .constant or record.deferred_initialization) break :blk null;
                break :blk try self.captureStablePlace(function, record.initialization orelse break :blk null, depth + 1);
            },
            .address_of => |target| try self.captureAddressedPlace(function, target, depth + 1),
            .move_value, .denied_implicit_copy => |value| try self.captureStablePlace(function, value, depth + 1),
            .explicit_cast => |cast| try self.captureStablePlace(function, cast.value, depth + 1),
            .value_sequence, .replacement => |block| try self.captureStablePlace(function, self.graph.blocks.items[@intFromEnum(block)].ret_val orelse return null, depth + 1),
            else => null,
        };
    }

    fn captureAddressedPlace(self: *Infer, function: graph_mod.GlobalFunctionId, node: graph_mod.GlobalNodeId, depth: usize) anyerror!?facts.InputPath {
        if (depth > 32) return null;
        return switch (self.graph.node(node).content) {
            .dereference => |read| try self.captureStablePlace(function, read.pointer, depth + 1),
            .struct_field_access => |field| blk: {
                var parent = (try self.captureAddressedPlace(function, field.value, depth + 1)) orelse break :blk null;
                parent.projections = try self.appendProjection(parent.projections, .{ .field = field.field_index });
                break :blk parent;
            },
            // Addressing a binding selects its local slot, not the caller
            // referent represented by a reference stored in that slot.
            else => null,
        };
    }

    fn captureStableInput(self: *Infer, function: graph_mod.GlobalFunctionId, node: graph_mod.GlobalNodeId, depth: usize) ?u32 {
        if (depth > 32) return null;
        return switch (self.graph.node(node).content) {
            .binding_use => |binding| if (self.inputIndex(function, binding)) |index| index else blk: {
                const record = self.graph.binding(binding);
                if (record.mutability != .constant) break :blk null;
                break :blk self.captureStableInput(function, record.initialization orelse break :blk null, depth + 1);
            },
            .move_value, .denied_implicit_copy => |value| self.captureStableInput(function, value, depth + 1),
            .explicit_cast => |cast| self.captureStableInput(function, cast.value, depth + 1),
            .value_sequence, .replacement => |block| self.captureStableInput(function, self.graph.blocks.items[@intFromEnum(block)].ret_val orelse return null, depth + 1),
            else => null,
        };
    }

    fn captureEventsBlock(self: *Infer, block_id: graph_mod.GlobalBlockId, events: *std.array_list.Managed(graph_mod.GlobalNodeId)) anyerror!bool {
        const block = self.graph.blocks.items[@intFromEnum(block_id)];
        const nodes = self.graph.node_refs.items[block.nodes.start..][0..block.nodes.len];
        for (nodes) |node| if (!try self.captureEventsNode(node, events)) return false;
        if (block.ret_val) |value| if (std.mem.indexOfScalar(graph_mod.GlobalNodeId, nodes, value) == null) {
            if (!try self.captureEventsNode(value, events)) return false;
        };
        return true;
    }

    fn captureEventsNode(self: *Infer, node: graph_mod.GlobalNodeId, events: *std.array_list.Managed(graph_mod.GlobalNodeId)) anyerror!bool {
        switch (self.graph.node(node).content) {
            .binding_declaration => |binding| {
                const record = self.graph.binding(binding);
                if (!record.deferred_initialization) if (record.initialization) |value| if (!try self.captureEventsNode(value, events)) return false;
            },
            .assignment => |write| if (!try self.captureEventsNode(write.value, events)) return false,
            .pointer_assignment => |write| {
                if (!try self.captureEventsNode(write.pointer, events) or !try self.captureEventsNode(write.value, events)) return false;
            },
            .struct_field_store => |write| {
                if (!try self.captureEventsNode(write.struct_ptr, events) or !try self.captureEventsNode(write.value, events)) return false;
            },
            .function_call => |call| {
                if (call.callee_value != null) return false;
                if (!try self.captureEventsNode(call.input, events)) return false;
            },
            .auto_deinit_binding => |id| {
                if (self.cleanup) |active| if (!active.roots.contains(id)) return true;
                const cleanup = self.graph.auto_deinits.items[@intFromEnum(id)];
                if (cleanup.input) |input| if (!try self.captureEventsNode(input, events)) return false;
            },
            .virtualize => |id| if (!try self.captureEventsNode(self.graph.virtualizes.items[@intFromEnum(id)].value, events)) return false,
            .struct_value_literal => |literal| {
                for (self.graph.value_fields.items[literal.fields.start..][0..literal.fields.len]) |field| if (!try self.captureEventsNode(field.value, events)) return false;
            },
            .choice_literal => |literal| {
                if (literal.payload) |value| if (!try self.captureEventsNode(value, events)) return false;
            },
            inline .list_literal, .array_literal => |literal| {
                for (self.graph.node_refs.items[literal.elements.start..][0..literal.elements.len]) |value| if (!try self.captureEventsNode(value, events)) return false;
            },
            .move_value, .denied_implicit_copy, .address_of => |value| if (!try self.captureEventsNode(value, events)) return false,
            .dereference => |read| if (!try self.captureEventsNode(read.pointer, events)) return false,
            .struct_field_access => |field| if (!try self.captureEventsNode(field.value, events)) return false,
            .choice_payload_access => |field| if (!try self.captureEventsNode(field.value, events)) return false,
            .explicit_cast => |cast| if (!try self.captureEventsNode(cast.value, events)) return false,
            inline .binary_operation, .comparison => |operation| {
                if (!try self.captureEventsNode(operation.left, events) or !try self.captureEventsNode(operation.right, events)) return false;
            },
            .code_block, .value_sequence, .replacement => |block| if (!try self.captureEventsBlock(block, events)) return false,
            .binding_use, .int_literal, .float_literal, .char_literal, .string_literal, .bool_literal, .type_literal, .definition_literal, .function_address, .declaration => {},
            // Branches, loops, short circuit evaluation and indirect writes
            // need a flow proof beyond this straight line subset.
            else => return false,
        }
        try events.append(node);
        return true;
    }

    const CaptureCleanupTarget = union(enum) { input: u32, local, unknown };

    fn captureCleanupTarget(self: *Infer, function: graph_mod.GlobalFunctionId, node: graph_mod.GlobalNodeId, depth: usize) CaptureCleanupTarget {
        if (depth > 32) return .unknown;
        return switch (self.graph.node(node).content) {
            .binding_use => |binding| if (self.inputIndex(function, binding)) |index| .{ .input = index } else .local,
            .struct_field_access => |field| self.captureCleanupTarget(function, field.value, depth + 1),
            .choice_payload_access => |field| self.captureCleanupTarget(function, field.value, depth + 1),
            .dereference => |read| blk: {
                if (self.captureStableInput(function, read.pointer, 0)) |input| break :blk .{ .input = input };
                if (self.graph.node(read.pointer).content == .address_of) break :blk self.captureCleanupTarget(function, self.graph.node(read.pointer).content.address_of, depth + 1);
                break :blk .unknown;
            },
            else => .unknown,
        };
    }

    // Return whether selected cleanup can retire the captured input. Local
    // whole-self consumption does not retire its borrowed fields; destructor
    // effects through those fields or auxiliaries still need their own proof.
    fn captureCleanupChanges(self: *Infer, function: graph_mod.GlobalFunctionId, id: graph_mod.GlobalAutoDeinitId, input: u32) anyerror!?bool {
        if (self.cleanup) |active| if (!active.roots.contains(id)) return false;
        const cleanup = self.graph.auto_deinits.items[@intFromEnum(id)];
        const target: CaptureCleanupTarget = if (cleanup.targetNode()) |node| self.captureCleanupTarget(function, node, 0) else .local;
        if (target == .unknown) return null;
        var changes = target == .input and target.input == input;
        // Structural fallback cleanup has distinct projected receiver facts.
        // Keep it outside this whole-receiver proof until modeled explicitly.
        for (0..cleanup.fields.len) |index| {
            const field_id: graph_mod.GlobalAutoDeinitFieldId = @enumFromInt(cleanup.fields.start + @as(u32, @intCast(index)));
            if (self.cleanup) |active| if (!active.fields.contains(field_id)) continue;
            return null;
        }
        if (cleanup.deinit_fn) |callee| {
            const summary = self.engine.summaryFor(callee) orelse return null;
            if (summary.opaque_storage_effects.len != 0 or summary.opaque_relocation_sources.len != 0 or summary.opaque_storage_empties.len != 0 or summary.invalidated_domains.len != 0) return null;
            const arguments = self.structArguments(cleanup.input orelse return null) orelse return null;
            for (summary.input_post_states) |post| {
                if (post.target.input_index == cleanup.self_field_index) {
                    if (post.target.projections.len == 0) continue;
                    if (target == .local) return null;
                    if (target.input == input) changes = true;
                } else {
                    if (post.target.input_index >= arguments.len) return null;
                    const auxiliary = self.captureStableInput(function, arguments[post.target.input_index].value, 0) orelse return null;
                    if (auxiliary == input) changes = true;
                }
            }
        }
        return changes;
    }

    fn captureEventPhase(self: *Infer, function: graph_mod.GlobalFunctionId, origin: CaptureOrigin, capture: facts.CapturedStorage) anyerror!@FieldType(facts.CapturedStorage, "phase") {
        if (capture.phase == .stale) return .stale;
        const fallback: @FieldType(facts.CapturedStorage, "phase") = if (capture.phase == .post) .stale else .entry;
        if (capture.path.projections.len != 0 or capture.path.storage_domain != null) return fallback;
        if (self.collecting_capture_sources) return fallback;
        const receiver_type = self.inputPathType(function, capture.path) orelse return fallback;
        if (self.captureTypeContainsVirtual(receiver_type, 0)) return fallback;
        // Other input roots remain caller-side alias obligations. The checker
        // must compare every reachable post-capture place with the call's
        // other post-state destinations before publishing this proof.
        var events = std.array_list.Managed(graph_mod.GlobalNodeId).init(self.allocator);
        defer events.deinit();
        if (!try self.captureEventsBlock(self.graph.function(function).body orelse return fallback, &events)) return fallback;
        var origin_index: ?usize = null;
        for (events.items, 0..) |node, index| {
            const matches = switch (origin) {
                .call => |call| node == call,
                .virtualize => |id| self.graph.node(node).content == .virtualize and self.graph.node(node).content.virtualize == id,
            };
            if (matches) {
                if (origin_index != null) return fallback;
                origin_index = index;
            }
        }
        const at = origin_index orelse return fallback;
        var initialized = false;
        var initialization_value: ?graph_mod.GlobalNodeId = null;
        var modified_after = false;
        for (events.items, 0..) |node, index| {
            const content = self.graph.node(node).content;
            switch (content) {
                .assignment => |write| {
                    if (self.inputIndex(function, write.binding) == capture.path.input_index) return fallback;
                },
                inline .pointer_assignment, .struct_field_store => |write| {
                    const pointer = if (@hasField(@TypeOf(write), "pointer")) write.pointer else write.struct_ptr;
                    const destination = (try self.captureStablePlace(function, pointer, 0)) orelse return fallback;
                    if (destination.input_index != capture.path.input_index) continue;
                    if (index > at) modified_after = true else if (index < at and content == .pointer_assignment and destination.projections.len == 0) {
                        initialized = true;
                        initialization_value = write.value;
                    }
                },
                .auto_deinit_binding => |id| {
                    const changes = (try self.captureCleanupChanges(function, id, capture.path.input_index)) orelse return fallback;
                    if (changes) {
                        if (index > at) modified_after = true else if (index < at) initialized = false;
                    }
                },
                .function_call => |call| {
                    const callee = self.graph.function(call.callee);
                    if (callee.body == null or callee.safety_primitive != .none) return fallback;
                    const summary = self.engine.summaryFor(call.callee) orelse return fallback;
                    const arguments = self.structArguments(call.input) orelse return fallback;
                    if (summary.opaque_storage_effects.len != 0 or summary.opaque_relocation_sources.len != 0 or summary.opaque_storage_empties.len != 0 or summary.invalidated_domains.len != 0) return fallback;
                    var changes = false;
                    for (summary.input_post_states) |post| {
                        if (post.target.input_index >= arguments.len) return fallback;
                        const input = self.captureStableInput(function, arguments[post.target.input_index].value, 0) orelse return fallback;
                        if (input != capture.path.input_index) continue;
                        // Any post-state is a possible relevant write or
                        // lifetime transition, including preserved occupancy.
                        changes = true;
                    }
                    if (changes) {
                        if (index > at) modified_after = true;
                        if (index == at and capture.phase == .entry) return fallback;
                        if (index < at) initialized = false;
                    }
                },
                else => {},
            }
        }
        if (modified_after) return if (capture.phase == .post or initialized) .stale else .entry;
        if (capture.phase == .post or initialized) {
            var sources = std.array_list.Managed(facts.InputPath).init(self.allocator);
            defer sources.deinit();
            try appendInputPath(&sources, capture.path);
            if (initialized) if (initialization_value) |value| {
                var initializer_events = std.array_list.Managed(graph_mod.GlobalNodeId).init(self.allocator);
                defer initializer_events.deinit();
                if (!try self.captureEventsNode(value, &initializer_events)) return fallback;
                // Final binding effects are valid provenance only for immutable
                // aliases. Mutable pointer-bearing RHS values need flow facts.
                for (initializer_events.items) |event| if (self.graph.node(event).content == .binding_use) {
                    const binding = self.graph.node(event).content.binding_use;
                    const record = self.graph.binding(binding);
                    if (self.inputIndex(function, binding) == null and record.mutability != .constant and self.typeContainsPointer(record.ty)) return fallback;
                };
                self.collecting_capture_sources = true;
                const effect = self.inferExpression(function, value) catch |err| {
                    self.collecting_capture_sources = false;
                    return err;
                };
                self.collecting_capture_sources = false;
                if (!try self.captureEffectSources(effect, &sources, 0)) return fallback;
            };
            if (capture.phase == .post and origin == .call) {
                const call = self.graph.node(origin.call).content.function_call;
                const summary = self.engine.summaryFor(call.callee) orelse return fallback;
                const arguments = self.structArguments(call.input) orelse return fallback;
                for (summary.input_post_states) |post| {
                    if (post.target.projections.len != 0 or post.target.input_index >= arguments.len) continue;
                    const receiver = self.captureStableInput(function, arguments[post.target.input_index].value, 0) orelse continue;
                    if (receiver != capture.path.input_index) continue;
                    self.collecting_capture_sources = true;
                    const effect = self.substituteOutput(function, post.value, arguments) catch |err| {
                        self.collecting_capture_sources = false;
                        return err;
                    };
                    self.collecting_capture_sources = false;
                    if (!try self.captureEffectSources(effect, &sources, 0)) return fallback;
                }
            }
            for (sources.items) |source| try self.recordCaptureLaterWrites(function, source, events.items[at + 1 ..]);
            return .post;
        }
        return .entry;
    }

    fn inferVirtualize(self: *Infer, function_id: graph_mod.GlobalFunctionId, id: graph_mod.GlobalVirtualizeId) !facts.ValueEffect {
        const virtualize = self.graph.virtualizes.items[@intFromEnum(id)];
        var result = try self.inferExpression(function_id, virtualize.value);
        const receiver_type = self.graph.semanticType(self.graph.node(virtualize.value).ty orelse return error.InvalidVirtualContractType);
        result.concurrent_receiver = receiver_type == .pointer and receiver_type.pointer.mutability == .concurrent;
        result.virtual_receiver_input = null;
        result.concurrent_receiver_inputs = &.{};
        const methods = self.graph.function_refs.items[virtualize.methods.start..][0..virtualize.methods.len];
        result.virtual_no_access = try self.engine.virtualNoAccess(self.allocator, methods);

        const receiver_paths = try self.inferInputPaths(function_id, virtualize.value);
        const receiver_value = try self.allocator.create(facts.ValueEffect);
        receiver_value.* = .{ .input_generation_dependencies = receiver_paths };
        result.domain_values = try self.allocator.dupe(facts.OutputDomainEffect, &.{.{ .domain_index = @import("access_bounds.zig").receiver_domain, .value = receiver_value }});
        if (virtualize.domains.len != 0) {
            const domain_values = try self.allocator.alloc(facts.OutputDomainEffect, virtualize.domains.len + 1);
            domain_values[virtualize.domains.len] = result.domain_values[0];
            var observations = std.array_list.Managed(facts.InputPath).init(self.allocator);
            try observations.appendSlice(result.input_generation_dependencies);
            for (virtualize.domains, domain_values[0..virtualize.domains.len]) |mapping, *domain| {
                var paths = std.array_list.Managed(facts.InputPath).init(self.allocator);
                var nested_domains = std.array_list.Managed(facts.InputDomain).init(self.allocator);
                var receiver_reads = std.array_list.Managed(facts.InputDomain).init(self.allocator);
                for (receiver_paths) |receiver| for (mapping.paths) |path| {
                    var projections = receiver.projections;
                    if (path.nested_domain != null or @import("access_bounds.zig").usesDomain(self.graph, virtualize.safety_methods, mapping.domain_index)) {
                        const selected = try @import("access_bounds.zig").mappingProjections(self.allocator, self.graph, virtualize.concrete_type, path.fields);
                        for (selected) |projection| projections = try self.appendProjection(projections, projection);
                    } else {
                        for (path.fields) |field| {
                            projections = try self.appendProjection(projections, .{ .field = field });
                        }
                    }
                    if (path.nested_domain) |nested| {
                        var target = facts.InputPath{ .input_index = receiver.input_index, .projections = projections };
                        if (self.graph.semanticType((try @import("access_bounds.zig").selectedType(self.graph, self.graph.function(function_id), target)).ty) == .pointer)
                            target.projections = try self.appendProjection(target.projections, .dereference);
                        try nested_domains.append(.{ .path = target, .domain_index = nested });
                        try appendDomain(&receiver_reads, .{ .path = target, .domain_index = @import("access_bounds.zig").receiver_domain });
                        try appendInputPath(&observations, target);
                        // Without ordered provenance, a factory that may
                        // retarget this slot cannot publish its final value as
                        // capture-time evidence. Preserve caller alias checks.
                        if (self.engine.summaryFor(function_id)) |summary| for (summary.input_accesses) |access| {
                            if (access.mode != .write) continue;
                            const conflict: facts.StorageObservationConflict = .{ .incompatible = access.target, .observed = target, .kind = .capture_update };
                            var found = false;
                            for (self.extra_capture_conflicts.items) |previous| if (!previous.captures_reachable and previous.kind == .capture_update and self.inputPathEqual(previous.incompatible, conflict.incompatible) and self.inputPathEqual(previous.observed, target)) {
                                found = true;
                                break;
                            };
                            if (!found) try self.extra_capture_conflicts.append(conflict);
                        };
                    } else try appendInputPath(&paths, .{ .input_index = receiver.input_index, .projections = projections });
                };
                const value = try self.allocator.create(facts.ValueEffect);
                value.* = .{ .input_generation_dependencies = try paths.toOwnedSlice(), .input_domains = try nested_domains.toOwnedSlice() };
                domain.* = .{ .domain_index = mapping.domain_index, .value = value };
                if (receiver_reads.items.len != 0) {
                    const reads = try self.allocator.create(facts.ValueEffect);
                    reads.* = .{ .input_domains = try receiver_reads.toOwnedSlice() };
                    domain.required_reads = reads;
                }
            }
            result.domain_values = domain_values;
            result.input_generation_dependencies = try observations.toOwnedSlice();
            return result;
        }
        // A receiver without named domains captures its reachable storage.
        // Callers resolve these paths to actual generations; concrete method
        // summaries never determine the shape or liveness of the handle.
        const captures = try self.allocator.alloc(facts.CapturedStorage, receiver_paths.len);
        for (receiver_paths, captures) |path, *capture| capture.* = .{
            .path = path,
            .phase = try self.captureEventPhase(function_id, .{ .virtualize = id }, .{ .path = path }),
        };
        result.input_captured_storages = captures;
        return result;
    }

    fn inferVirtualCall(
        self: *Infer,
        function_id: graph_mod.GlobalFunctionId,
        call_node: graph_mod.GlobalNodeId,
        virtual_call_id: graph_mod.GlobalVirtualCallId,
    ) !facts.ValueEffect {
        const call = self.graph.virtual_calls.items[@intFromEnum(virtual_call_id)];
        const summary = try self.virtualSummary(call.safety_methods) orelse return .{};
        const arguments = self.structArguments(call.input) orelse return .{};
        return self.substitute_summary_outputs(function_id, summary.outputs, arguments, call_node);
    }

    fn structArguments(self: *Infer, node_id: graph_mod.GlobalNodeId) ?[]const graph_mod.ValueField {
        var current = node_id;
        while (true) switch (self.graph.node(current).content) {
            .struct_value_literal => |literal| return self.graph.value_fields.items[literal.fields.start..][0..literal.fields.len],
            .value_sequence, .replacement => |block| current = self.graph.blocks.items[@intFromEnum(block)].ret_val orelse return null,
            else => return null,
        };
    }

    fn inferAggregate(
        self: *Infer,
        function_id: graph_mod.GlobalFunctionId,
        node_id: graph_mod.GlobalNodeId,
        fields_range: primitives.Range(graph_mod.GlobalValueFieldId),
    ) !facts.ValueEffect {
        if (self.graph.node(node_id).ty == null) return .{};
        const source_fields = self.graph.value_fields.items[fields_range.start..][0..fields_range.len];
        const output_fields = try self.allocator.alloc(facts.OutputFieldEffect, source_fields.len);
        var result: facts.ValueEffect = .{};
        for (source_fields, 0..) |field, position| {
            const value = try self.allocator.create(facts.ValueEffect);
            value.* = try self.inferExpression(function_id, field.value);
            // Aggregate safety facts are storage-position based. This mirrors
            // the runtime checker and the pre-GlobalSG safety model; source
            // field labels may differ from the contextual storage field names.
            output_fields[position] = .{ .index = @intCast(position), .value = value };
            result = try self.mergeValueEffects(result, value.*);
            result.variants = &.{};
            result.known_choice_variant = null;
        }
        result.fields = output_fields;
        // The explicit dependency belongs to the field that introduced it.
        // Keep it there rather than making every sibling replacement retain
        // the aggregate's flattened roots as intrinsic dependencies.
        result.explicit_dependency = false;
        // A destructor creates a cleanup obligation, not necessarily a fresh
        // storage lifetime. Shape anchors and scalar owners must not introduce
        // extra roots that couple independently replaced backing allocations.
        if (types.hasDestructor(self.graph, self.graph.node(node_id).ty.?))
            result.fresh_cleanup_obligation = true;
        return result;
    }

    fn inferElements(self: *Infer, function_id: graph_mod.GlobalFunctionId, range: graph_mod.NodeRange) !facts.ValueEffect {
        var result: facts.ValueEffect = .{};
        // Share the checker's empty aggregate representation. A single
        // nonempty child restores all projections, including empty neighbors.
        var output_fields: ?[]facts.OutputFieldEffect = null;
        for (self.graph.node_refs.items[range.start..][0..range.len], 0..) |element, index| {
            const effect = try self.inferExpression(function_id, element);
            if (facts.isEmptyValue(effect)) {
                if (output_fields) |stored| stored[index] = .{ .index = @intCast(index), .value = &facts.empty_value_effect };
                continue;
            }
            if (output_fields == null) {
                output_fields = try self.allocator.alloc(facts.OutputFieldEffect, range.len);
                for (output_fields.?[0..index], 0..) |*field, prior| field.* = .{ .index = @intCast(prior), .value = &facts.empty_value_effect };
            }
            const value = try self.allocator.create(facts.ValueEffect);
            value.* = effect;
            output_fields.?[index] = .{ .index = @intCast(index), .value = value };
            result = try self.mergeValueEffects(result, value.*);
            result.variants = &.{};
            result.known_choice_variant = null;
        }
        result.fields = output_fields orelse &.{};
        result.explicit_dependency = false;
        return result;
    }

    fn inferOpaqueRead(
        self: *Infer,
        function_id: graph_mod.GlobalFunctionId,
        node_id: graph_mod.GlobalNodeId,
        pointer: graph_mod.GlobalNodeId,
        projection: ?facts.Projection,
        effect: facts.ValueEffect,
    ) !facts.ValueEffect {
        const ty = self.graph.node(node_id).ty orelse return .{};
        if (!self.typeContainsPointer(ty)) return self.scalar_storage_effect(effect);
        // A pointer held in a by-value Args field needs a dereference to load
        // its referent rather than copying the field's reference-slot facts.
        const input_paths = try self.inferPointeePaths(function_id, pointer);
        var pointee = effect;
        // The relation describes the address being loaded. A reference
        // contained in that slot can designate unrelated storage.
        pointee.reference_relation = null;
        if (input_paths.len != 0) {
            pointee.input_dependencies = &.{};
            pointee.input_places = &.{};
            pointee.input_place_values = if (projection) |selected|
                try self.projectInputPaths(input_paths, selected)
            else
                input_paths;
        }
        const direct = try self.inferInputPaths(function_id, pointer);
        const sources = if (direct.len != 0) direct else try self.opaqueGenerationSourcePaths(pointee);
        return self.withOpaqueGenerationDependencies(sources, pointee);
    }

    fn inferOpaqueReadFromSyntax(
        self: *Infer,
        function_id: graph_mod.GlobalFunctionId,
        node_id: graph_mod.GlobalNodeId,
        effect: facts.ValueEffect,
    ) !facts.ValueEffect {
        const ty = self.graph.node(node_id).ty orelse return effect;
        if (!self.typeContainsPointer(ty)) return self.scalar_read_effect(effect);
        return self.withOpaqueGenerationDependencies(try self.inferOpaqueReadInputPaths(function_id, node_id), effect);
    }

    fn inferOpaqueReadInputPaths(self: *Infer, function_id: graph_mod.GlobalFunctionId, node_id: graph_mod.GlobalNodeId) ![]const facts.InputPath {
        return switch (self.graph.node(node_id).content) {
            .move_value, .denied_implicit_copy => |value| self.inferOpaqueReadInputPaths(function_id, value),
            .struct_field_access => |access| self.inferOpaqueReadInputPaths(function_id, access.value),
            .choice_payload_access => |access| self.inferOpaqueReadInputPaths(function_id, access.value),
            .dereference => |dereference| self.inferInputPaths(function_id, dereference.pointer),
            .array_index => |index| self.inferInputPaths(function_id, index.array_ptr),
            else => &.{},
        };
    }

    fn inputPathType(self: *Infer, function_id: graph_mod.GlobalFunctionId, path: facts.InputPath) ?graph_mod.GlobalTypeId {
        const selected = @import("access_bounds.zig").selectedType(self.graph, self.graph.function(function_id), path) catch return null;
        return selected.ty;
    }

    fn inferPointeePaths(self: *Infer, function_id: graph_mod.GlobalFunctionId, pointer: graph_mod.GlobalNodeId) ![]const facts.InputPath {
        return self.normalizePointeePaths(function_id, pointer, try self.inferInputPaths(function_id, pointer));
    }

    // Capture caller-relative destinations before RHS inference. A checked
    // replacement reuses that same capture for old cleanup and final commit.
    fn inferWriteTargets(self: *Infer, function_id: graph_mod.GlobalFunctionId, node: graph_mod.GlobalNodeId, states: []const facts.PlacePostState) anyerror![]const facts.InputPath {
        if (self.replacement_storage) |captured| if (captured.write == node) return captured.targets;
        // A last-visited assignment cannot identify the destination of a
        // later write. Preserve the candidates collected across branches.
        const previous = self.reading_access_targets;
        self.reading_access_targets = true;
        defer self.reading_access_targets = previous;
        const paths: []const facts.InputPath = switch (self.graph.node(node).content) {
            .pointer_assignment => |write| try self.inferPointeePaths(function_id, write.pointer),
            .struct_field_store => |write| try self.projectInputPaths(try self.inferPointeePaths(function_id, write.struct_ptr), .{ .field = write.field_index }),
            .array_store => |write| try self.projectInputPaths(try self.inferPointeePaths(function_id, write.array_ptr), if (self.staticIndex(write.index)) |index| .{ .static_index = index } else .dynamic_index),
            else => &.{},
        };
        return self.currentReferenceTargets(paths, states);
    }

    fn referenceValueTargets(self: *Infer, function: graph_mod.GlobalFunctionId, value: graph_mod.GlobalNodeId, states: []const facts.PlacePostState) !?[]const facts.InputPath {
        const ty = self.graph.node(value).ty orelse return null;
        if (self.graph.semanticType(ty) != .pointer) return null;
        const paths = try self.inferPointeePaths(function, value);
        if (paths.len == 0) return null;
        return try self.currentReferenceTargets(paths, states);
    }

    fn setReferenceTargets(self: *Infer, states: *std.array_list.Managed(facts.PlacePostState), targets: []const facts.InputPath, references: ?[]const facts.InputPath, refresh: bool) void {
        for (states.items) |*state| for (targets) |target| {
            if (self.inputPathEqual(state.target, target)) {
                state.reference_targets = if (targets.len == 1) references else null;
                state.reference_refresh = refresh;
            }
        };
    }

    fn writeReferenceSlots(self: *Infer, function: graph_mod.GlobalFunctionId, node: graph_mod.GlobalNodeId, states: []const facts.PlacePostState) ![]const facts.InputPath {
        const pointer = switch (self.graph.node(node).content) {
            .pointer_assignment => |write| write.pointer,
            else => return &.{},
        };
        var slots = std.array_list.Managed(facts.InputPath).init(self.allocator);
        for (try self.currentReferenceTargets(try self.inferInputPaths(function, pointer), states)) |path| {
            const ty = self.inputPathType(function, path) orelse continue;
            if (self.graph.semanticType(ty) == .pointer) try appendInputPath(&slots, path);
        }
        return slots.toOwnedSlice();
    }

    fn refreshCapturedReferenceSlots(self: *Infer, function: graph_mod.GlobalFunctionId, node: graph_mod.GlobalNodeId, states: *std.array_list.Managed(facts.PlacePostState)) !void {
        const captured = self.replacement_storage orelse return;
        if (captured.write != node or captured.targets.len != 1) return;
        for (captured.reference_slots) |slot| {
            // Replacing the storage containing the reference does not renew a
            // new value installed at its old field coordinates.
            if (self.inputPathPrefix(captured.targets[0], slot)) continue;
            var references: []const facts.InputPath = &.{};
            if (self.findInputPostState(states.items, slot)) |post| {
                if (post.initializedness != .initialized) continue;
                references = post.reference_targets orelse continue;
            } else {
                references = try self.projectInputPaths(&.{slot}, .dereference);
            }
            if (references.len != 1 or !self.inputPathEqual(references[0], captured.targets[0])) continue;
            var found = false;
            for (states.items) |*post| if (self.inputPathEqual(post.target, slot)) {
                post.reference_refresh = true;
                found = true;
                break;
            };
            if (!found) try states.append(.{
                .target = slot,
                .initializedness = .initialized,
                .value = try self.inputPlaceValueEffect(slot),
                .reference_targets = references,
                .reference_refresh = true,
            });
        }
        _ = function;
    }

    // Coordinates in a recorded reference value are already entry-relative.
    // Do not reinterpret their prefix using later writes to the source slot.
    // Only dereferences still present in the access suffix observe current slots.
    fn currentReferenceTargets(self: *Infer, paths: []const facts.InputPath, states: []const facts.PlacePostState) ![]const facts.InputPath {
        var result = std.array_list.Managed(facts.InputPath).init(self.allocator);
        for (paths) |path| {
            var current = std.array_list.Managed(facts.InputPath).init(self.allocator);
            try current.append(.{ .input_index = path.input_index, .storage_domain = path.storage_domain });
            for (path.projections) |projection| {
                var next = std.array_list.Managed(facts.InputPath).init(self.allocator);
                for (current.items) |prefix| {
                    const stored = if (projection == .dereference) self.findInputPostState(states, prefix) else null;
                    if (stored) |state| if (state.reference_targets) |references| {
                        for (references) |reference| try appendInputPath(&next, reference);
                        continue;
                    };
                    try appendInputPath(&next, .{ .input_index = prefix.input_index, .storage_domain = prefix.storage_domain, .projections = try self.appendProjection(prefix.projections, projection) });
                }
                current.deinit();
                current = next;
            }
            for (current.items) |target| try appendInputPath(&result, target);
            current.deinit();
        }
        return result.toOwnedSlice();
    }

    // Return an exact input coordinate before applying outer projections. A
    // wrapper returning a holder must preserve identity through holder.field&,
    // not only when its call is itself the complete write destination.
    fn inferForwardedInputPaths(self: *Infer, function_id: graph_mod.GlobalFunctionId, call: anytype) anyerror![]const facts.InputPath {
        if (call.callee_value != null) return &.{};
        const callee = self.graph.function(call.callee);
        if (self.structArguments(call.input)) |arguments| {
            if (callee.safety_primitive == .trusted_concurrent_view or self.isZeroReferenceOffset(callee, arguments))
                return self.inferInputPaths(function_id, arguments[0].value);
        }
        if (callee.flags.is_c_abi or callee.safety_primitive != .none or callee.output.len != 1) return &.{};
        const ty = self.graph.fields.items[callee.output.start].ty;
        if (self.graph.semanticType(ty) != .pointer) return &.{};
        const input = self.graph.node(call.input).content;
        if (input != .struct_value_literal) return &.{};
        for (self.graph.fields.items[callee.input.start..][0..callee.input.len], 0..) |field, index| {
            if (!types.equal(self.graph, field.ty, ty) or index >= input.struct_value_literal.fields.len) continue;
            if (!try @import("lexical_forwarding.zig").proves(self.allocator, self.graph, callee, .{ .input_index = @intCast(index), .output_index = 0 }, false)) continue;
            return self.inferInputPaths(function_id, self.graph.value_fields.items[input.struct_value_literal.fields.start + index].value);
        }
        return &.{};
    }

    fn normalizePointeePaths(self: *Infer, function_id: graph_mod.GlobalFunctionId, pointer: graph_mod.GlobalNodeId, paths: []const facts.InputPath) ![]const facts.InputPath {
        const pointer_ty = self.graph.node(pointer).ty orelse return paths;
        const pointer_type = self.graph.semanticType(pointer_ty);
        if (pointer_type != .pointer) return paths;
        var result = std.array_list.Managed(facts.InputPath).init(self.allocator);
        const function = self.graph.function(function_id);
        for (paths) |path| {
            if (path.input_index >= function.input.len) continue;
            var ty = self.graph.fields.items[function.input.start + path.input_index].ty;
            // Input pointer coordinates already denote their referent. A
            // pointer stored inside it needs an explicit dereference instead
            // of describing a write to the field holding that pointer.
            if (self.graph.semanticType(ty) == .pointer) ty = self.graph.semanticType(ty).pointer.child;
            var projections = std.array_list.Managed(facts.Projection).init(self.allocator);
            for (path.projections) |projection| {
                if (projection != .dereference and self.graph.semanticType(ty) == .pointer) {
                    try projections.append(.dereference);
                    ty = self.graph.semanticType(ty).pointer.child;
                }
                try projections.append(projection);
                ty = switch (projection) {
                    .field => |index| blk: {
                        const fields = types.fields(self.graph, ty) orelse break :blk ty;
                        if (index >= fields.len) break :blk ty;
                        break :blk (self.graph.fields.items[fields.start + index]).ty;
                    },
                    .variant => |index| blk: {
                        const variants = types.variants(self.graph, ty) orelse break :blk ty;
                        if (index >= variants.len) break :blk ty;
                        break :blk self.graph.variants.items[variants.start + index].payload_type orelse ty;
                    },
                    .static_index, .dynamic_index => types.arrayElement(self.graph, ty) orelse ty,
                    .dereference => if (self.graph.semanticType(ty) == .pointer) self.graph.semanticType(ty).pointer.child else ty,
                };
            }
            if (self.graph.semanticType(ty) == .pointer and !types.equal(self.graph, ty, pointer_type.pointer.child))
                try projections.append(.dereference);
            try appendInputPath(&result, .{ .input_index = path.input_index, .projections = try projections.toOwnedSlice() });
        }
        return result.toOwnedSlice();
    }

    fn inferInputPaths(self: *Infer, function_id: graph_mod.GlobalFunctionId, node_id: graph_mod.GlobalNodeId) anyerror![]const facts.InputPath {
        if (self.evaluated_values) |evaluated| if (evaluated.get(node_id)) |entry| if (entry.input_paths) |paths| return paths;
        return switch (self.graph.node(node_id).content) {
            .value_sequence, .replacement => |block| blk: {
                const value = self.graph.blocks.items[@intFromEnum(block)].ret_val orelse break :blk &.{};
                break :blk try self.inferInputPaths(function_id, value);
            },
            .function_call => |call| self.inferForwardedInputPaths(function_id, call),
            .binding_use => |binding| if (self.inputIndex(function_id, binding)) |index|
                try self.oneInputPath(index, &.{})
            else
                (if (self.reading_access_targets) self.access_place_bindings.get(binding) else null) orelse self.place_bindings.get(binding) orelse &.{},
            .address_of => |value| self.inferInputPaths(function_id, value),
            .move_value, .denied_implicit_copy => |value| self.inferInputPaths(function_id, value),
            // A reference stored in a by-value Args field denotes a caller
            // referent only after an explicit dereference projection. Keeping
            // the field-slot path here loses returned field-address provenance.
            .dereference => |value| self.inferPointeePaths(function_id, value.pointer),
            .explicit_cast => |cast| if (self.graph.types.items[@intFromEnum(cast.target_type)] == .pointer)
                self.inferInputPaths(function_id, cast.value)
            else
                &.{},
            .struct_field_access => |access| self.projectInputPaths(
                try self.inferInputPaths(function_id, access.value),
                .{ .field = access.field_index },
            ),
            .choice_payload_access => |access| blk: {
                const ty = self.graph.node(access.value).ty orelse break :blk &.{};
                const index = self.variantIndex(ty, access.variant) orelse break :blk &.{};
                break :blk try self.projectInputPaths(try self.inferInputPaths(function_id, access.value), .{ .variant = index });
            },
            .array_index => |index| self.projectInputPaths(
                try self.inferInputPaths(function_id, index.array_ptr),
                if (self.staticIndex(index.index)) |value| .{ .static_index = value } else .dynamic_index,
            ),
            else => &.{},
        };
    }

    fn substituteOutput(
        self: *Infer,
        function_id: graph_mod.GlobalFunctionId,
        effect: facts.ValueEffect,
        arguments: []const graph_mod.ValueField,
    ) !facts.ValueEffect {
        return self.substituteOutputWithOverride(function_id, effect, arguments, null);
    }

    const ArgumentFacts = struct {
        effect: ?facts.ValueEffect = null,
        paths: ?[]const facts.InputPath = null,
        pointee: ?facts.ValueEffect = null,
        pointee_ready: bool = false,
    };

    /// Queries are shared only during one substitution, with unchanged binding
    /// and place facts. Nested calls create their own context; none survives a
    /// statement, branch transition or summary reevaluation.
    const SubstitutionContext = struct {
        infer: *Infer,
        function: graph_mod.GlobalFunctionId,
        arguments: []const graph_mod.ValueField,
        entries: []ArgumentFacts,
        // A submitted input is an aggregate of already evaluated by-value
        // arguments. It has no expression whose address can be evaluated again.
        snapshot: ?facts.ValueEffect = null,

        fn init(infer: *Infer, function: graph_mod.GlobalFunctionId, arguments: []const graph_mod.ValueField, buffer: []ArgumentFacts) !SubstitutionContext {
            const entries = if (arguments.len <= buffer.len) buffer[0..arguments.len] else try infer.allocator.alloc(ArgumentFacts, arguments.len);
            @memset(entries, .{});
            return .{ .infer = infer, .function = function, .arguments = arguments, .entries = entries };
        }

        fn deinit(self: SubstitutionContext, buffer: []ArgumentFacts) void {
            if (self.entries.len > buffer.len) self.infer.allocator.free(self.entries);
        }

        fn effect(self: *SubstitutionContext, index: u32) !facts.ValueEffect {
            const entry = &self.entries[index];
            if (entry.effect == null) {
                entry.effect = if (self.snapshot) |value|
                    try self.infer.projectStagedOutput(value, .{ .field = index })
                else
                    try self.infer.inferExpression(self.function, self.arguments[index].value);
            }
            return entry.effect.?;
        }

        fn paths(self: *SubstitutionContext, index: u32) ![]const facts.InputPath {
            if (self.snapshot != null) return &.{};
            const entry = &self.entries[index];
            if (entry.paths == null)
                entry.paths = try self.infer.inferInputPaths(self.function, self.arguments[index].value);
            return entry.paths.?;
        }

        fn pointee(self: *SubstitutionContext, index: u32) !?facts.ValueEffect {
            if (self.snapshot != null) return null;
            const entry = &self.entries[index];
            if (!entry.pointee_ready) {
                entry.pointee = try self.infer.localPointeeEffect(self.function, self.arguments[index].value);
                entry.pointee_ready = true;
            }
            return entry.pointee;
        }
    };

    fn substituteOutputWithOverride(
        self: *Infer,
        function_id: graph_mod.GlobalFunctionId,
        effect: facts.ValueEffect,
        arguments: []const graph_mod.ValueField,
        override: ?SymbolicInputOverride,
    ) !facts.ValueEffect {
        if (!requiresOutputSubstitution(effect)) return effect;
        var buffer: [4]ArgumentFacts = undefined;
        var context = try SubstitutionContext.init(self, function_id, arguments, &buffer);
        defer context.deinit(&buffer);
        return self.substituteOutputInContext(effect, override, &context);
    }

    fn substituteOutputInContext(
        self: *Infer,
        effect: facts.ValueEffect,
        override: ?SymbolicInputOverride,
        context: *SubstitutionContext,
    ) !facts.ValueEffect {
        if (!requiresOutputSubstitution(effect)) return effect;
        const function_id = context.function;
        const arguments = context.arguments;
        var result: facts.ValueEffect = .{
            .static_reference = effect.static_reference,
            .observes_fresh_backing = effect.observes_fresh_backing,
            .concurrent_receiver = effect.concurrent_receiver,
            .explicit_dependency = effect.explicit_dependency,
            .fresh_dependencies = effect.fresh_dependencies,
            .fresh_cleanup_obligation = effect.fresh_cleanup_obligation,
            .fresh_owned_roots = effect.fresh_owned_roots,
            .fresh_storage_capabilities = effect.fresh_storage_capabilities,
            .fresh_acquisition_origins = effect.fresh_acquisition_origins,
            .unavailable_fresh_storage = effect.unavailable_fresh_storage,
            .integer_address = effect.integer_address,
            .foreign_storage = effect.foreign_storage,
            .storage_capability_incomplete = effect.storage_capability_incomplete,
            .reference_target_incomplete = effect.reference_target_incomplete,
            .input_storage_authorizations = &.{},
            .known_choice_variant = effect.known_choice_variant,
        };

        var input_domains = std.array_list.Managed(facts.InputDomain).init(self.allocator);
        for (effect.input_domains) |domain| {
            var resolved = false;
            if (domain.path.input_index < context.entries.len) {
                var value = (try context.pointee(domain.path.input_index)) orelse try context.effect(domain.path.input_index);
                for (domain.path.projections) |projection| value = try self.projectValueEffect(value, projection);
                for (value.domain_values) |mapped| if (mapped.domain_index == domain.domain_index) {
                    result = try self.mergeValueEffects(result, mapped.value.*);
                    resolved = true;
                };
            }
            if (!resolved) {
                const paths = try self.substituteRequiredInputPathInContext(function_id, domain.path, arguments, override, context);
                for (paths) |path| try appendDomain(&input_domains, .{ .path = path, .domain_index = domain.domain_index });
            }
        }
        result.input_domains = try input_domains.toOwnedSlice();
        const domain_values = try self.allocator.alloc(facts.OutputDomainEffect, effect.domain_values.len);
        for (effect.domain_values, domain_values) |domain, *mapped| {
            const value = try self.allocator.create(facts.ValueEffect);
            value.* = try self.substituteOutputInContext(domain.value.*, override, context);
            mapped.* = .{ .domain_index = domain.domain_index, .value = value };
            if (domain.required_reads) |reads| {
                const substituted = try self.allocator.create(facts.ValueEffect);
                substituted.* = try self.substituteOutputInContext(reads.*, override, context);
                mapped.required_reads = substituted;
            }
            // Folding a known domain also transports its locating reads. These
            // effects are already relative to this caller, unlike the selector.
            for (domain.value.input_domains) |selector| {
                if (selector.path.input_index >= context.entries.len) continue;
                var selected = (try context.pointee(selector.path.input_index)) orelse try context.effect(selector.path.input_index);
                for (selector.path.projections) |projection| selected = try self.projectValueEffect(selected, projection);
                for (selected.domain_values) |inner| if (inner.domain_index == selector.domain_index) {
                    mapped.required_reads = try self.mergeRegionReads(mapped.required_reads, inner.required_reads);
                };
            }
        }
        result.domain_values = domain_values;

        const executions = try self.allocator.alloc(facts.FreshExecution, effect.fresh_executions.len);
        for (effect.fresh_executions, executions) |execution, *mapped| {
            const inputs = try self.allocator.create(facts.ValueEffect);
            inputs.* = try self.substituteOutputInContext(execution.inputs.*, override, context);
            mapped.* = .{ .source = execution.source, .input_type = execution.input_type, .transfers_custody = execution.transfers_custody, .result = execution.result, .inputs = inputs };
        }
        result.fresh_executions = executions;
        for (effect.input_execution_receipts) |path| {
            if (path.input_index >= context.entries.len) continue;
            var value = if (override) |symbolic|
                if (symbolic.input_index == path.input_index) symbolic.effect else try context.effect(path.input_index)
            else
                try context.effect(path.input_index);
            if ((try context.paths(path.input_index)).len == 0) {
                if (try context.pointee(path.input_index)) |pointee| value = pointee;
            }
            for (path.projections) |projection| value = try self.projectValueEffect(value, projection);
            result.input_execution_receipts = try self.union_input_paths(result.input_execution_receipts, value.input_execution_receipts);
            result.fresh_executions = try self.mergeFreshExecutions(result.fresh_executions, value.fresh_executions);
        }
        for (effect.input_storage_authorizations) |path| {
            if (path.input_index >= context.entries.len) {
                result.storage_capability_incomplete = true;
                continue;
            }
            var value = if (override) |symbolic|
                if (symbolic.input_index == path.input_index) symbolic.effect else try context.effect(path.input_index)
            else
                try context.effect(path.input_index);
            if ((try context.paths(path.input_index)).len == 0) {
                if (try context.pointee(path.input_index)) |pointee| value = pointee;
            }
            for (path.projections) |projection| value = try self.projectValueEffect(value, projection);
            if (!try self.retainStorageAuthorization(&result, value)) result.storage_capability_incomplete = true;
        }
        for (effect.input_storage_capabilities) |path| {
            if (path.input_index >= context.entries.len) continue;
            var value = if (override) |symbolic|
                if (symbolic.input_index == path.input_index) symbolic.effect else try context.effect(path.input_index)
            else
                try context.effect(path.input_index);
            if ((try context.paths(path.input_index)).len == 0) {
                if (try context.pointee(path.input_index)) |pointee| value = pointee;
            }
            for (path.projections) |projection| value = try self.projectValueEffect(value, projection);
            result = try self.mergeValueEffects(result, try self.scalar_storage_effect(value));
        }
        for (effect.input_acquisition_origins) |path| {
            if (path.input_index >= context.entries.len) continue;
            var value = if (override) |symbolic|
                if (symbolic.input_index == path.input_index) symbolic.effect else try context.effect(path.input_index)
            else
                try context.effect(path.input_index);
            if ((try context.paths(path.input_index)).len == 0) {
                if (try context.pointee(path.input_index)) |pointee| value = pointee;
            }
            for (path.projections) |projection| value = try self.projectValueEffect(value, projection);
            const scalar = try self.scalar_storage_effect(value);
            result.input_acquisition_origins = try self.union_input_paths(result.input_acquisition_origins, scalar.input_acquisition_origins);
            result.input_acquisition_origins = try self.union_input_paths(result.input_acquisition_origins, scalar.input_storage_capabilities);
            result.fresh_acquisition_origins = try self.unionFreshOrigins(result.fresh_acquisition_origins, scalar.fresh_acquisition_origins);
            result.fresh_acquisition_origins = try self.unionFreshOrigins(result.fresh_acquisition_origins, scalar.fresh_storage_capabilities);
        }
        var input_places = std.array_list.Managed(facts.InputPath).init(self.allocator);
        for (effect.input_places) |path| {
            const mapped = try self.substituteRequiredInputPathInContext(function_id, path, arguments, override, context);
            for (mapped) |candidate| try appendInputPath(&input_places, candidate);
        }
        result.input_places = try input_places.toOwnedSlice();

        var input_generations = std.array_list.Managed(facts.InputPath).init(self.allocator);
        for (effect.input_generation_dependencies) |path| {
            const mapped = try self.substituteRequiredInputPathInContext(function_id, path, arguments, override, context);
            for (mapped) |candidate| try appendInputPath(&input_generations, candidate);
        }
        result.input_generation_dependencies = try input_generations.toOwnedSlice();
        var captured_storages = std.array_list.Managed(facts.CapturedStorage).init(self.allocator);
        for (effect.input_captured_storages) |capture| {
            const mapped = try self.substituteRequiredInputPathInContext(function_id, capture.path, arguments, override, context);
            for (mapped) |candidate| try appendCapturedStorage(&captured_storages, .{ .path = candidate, .phase = capture.phase });
        }
        result.input_captured_storages = try captured_storages.toOwnedSlice();

        var receiver_values = std.array_list.Managed(facts.InputPath).init(self.allocator);
        for (effect.input_receiver_values) |path| {
            if (path.input_index >= context.entries.len) continue;
            if ((try context.paths(path.input_index)).len == 0) {
                if (try context.pointee(path.input_index)) |pointee| {
                    var value = pointee;
                    for (path.projections) |projection| value = try self.projectValueEffect(value, projection);
                    result = try self.mergeValueEffects(result, try self.validityOnlyEffect(value));
                    continue;
                }
            }
            const mapped = try self.substituteRequiredInputPathInContext(function_id, path, arguments, override, context);
            for (mapped) |candidate| try appendInputPath(&receiver_values, candidate);
        }
        result.input_receiver_values = try receiver_values.toOwnedSlice();

        var input_place_values = std.array_list.Managed(facts.InputPath).init(self.allocator);
        var input_place_value_overrides: facts.ValueEffect = .{};
        for (effect.input_place_values) |path| {
            if (path.input_index >= context.entries.len) continue;
            if (override) |symbolic| if (symbolic.input_index == path.input_index) {
                var value = symbolic.effect;
                for (path.projections) |projection| value = try self.projectValueEffect(value, projection);
                input_place_value_overrides = try self.mergeValueEffects(input_place_value_overrides, value);
                continue;
            };
            if ((try context.paths(path.input_index)).len == 0) {
                if (try context.pointee(path.input_index)) |pointee| {
                    var value = pointee;
                    for (path.projections) |projection| value = try self.projectValueEffect(value, projection);
                    input_place_value_overrides = try self.mergeValueEffects(input_place_value_overrides, value);
                    continue;
                }
            }
            const mapped = try self.substituteRequiredInputPathInContext(function_id, path, arguments, override, context);
            for (mapped) |candidate| try appendInputPath(&input_place_values, candidate);
        }
        result.input_place_values = try input_place_values.toOwnedSlice();
        result = try self.mergeValueEffects(result, input_place_value_overrides);

        var input_owned_roots = std.array_list.Managed(facts.InputPath).init(self.allocator);
        for (effect.input_owned_roots) |path| {
            const mapped = try self.substituteRequiredInputPathInContext(function_id, path, arguments, override, context);
            for (mapped) |candidate| try appendInputPath(&input_owned_roots, candidate);
        }
        result.input_owned_roots = try input_owned_roots.toOwnedSlice();

        var opaque_generations = std.array_list.Managed(facts.InputPath).init(self.allocator);
        for (effect.opaque_generation_dependencies) |path| {
            const mapped = try self.substituteRequiredInputPathInContext(function_id, path, arguments, override, context);
            for (mapped) |candidate| try appendInputPath(&opaque_generations, candidate);
        }
        result.opaque_generation_dependencies = try opaque_generations.toOwnedSlice();

        var opaque_storages = std.array_list.Managed(facts.InputPath).init(self.allocator);
        for (effect.opaque_storage_dependencies) |path| {
            const mapped = try self.substituteRequiredInputPathInContext(function_id, path, arguments, override, context);
            for (mapped) |candidate| try appendInputPath(&opaque_storages, candidate);
        }
        result.opaque_storage_dependencies = try opaque_storages.toOwnedSlice();

        var forwarded_owner: ?facts.FreshEffectSource = null;
        for (effect.input_dependencies) |dependency| {
            if (dependency.path.input_index >= context.entries.len) continue;
            if (override) |symbolic| {
                if (symbolic.input_index == dependency.path.input_index and dependency.path.projections.len == 0)
                    continue;
            }
            var argument = if (override) |symbolic|
                if (symbolic.input_index == dependency.path.input_index)
                    symbolic.effect
                else
                    try context.effect(dependency.path.input_index)
            else
                try context.effect(dependency.path.input_index);
            if (dependency.validity_only and dependency.path.projections.len != 0 and dependency.path.projections[0] != .dereference) {
                if (try context.pointee(dependency.path.input_index)) |pointee|
                    argument = pointee;
            }
            for (dependency.path.projections) |projection|
                argument = try self.projectValueEffect(argument, projection);
            argument = if (dependency.transfers_ownership)
                try self.withOwnershipTransfer(argument)
            else
                try self.withoutOwnershipTransfer(argument);
            if (dependency.validity_only) argument = try self.validityOnlyEffect(argument);
            if (dependency.transfers_ownership and !dependency.validity_only and effect.input_dependencies.len == 1 and
                argument.owns_fresh_backing and argument.fresh_owned_roots.len == 1)
                forwarded_owner = argument.fresh_owned_roots[0];
            const static_reference = if (effect.input_dependencies.len == 1 and effect.input_places.len == 0 and
                effect.input_place_values.len == 0 and effect.fields.len == 0 and effect.variants.len == 0)
                argument.static_reference
            else
                null;
            const base = if (effect.fields_are_updates and effect.input_dependencies.len == 1 and result.fields.len == 0)
                projectedUpdateBase(argument)
            else
                null;
            result = try self.mergeValueEffects(result, argument);
            if (base) |path| {
                result.fields_are_updates = argument.fields_are_updates;
                if (!argument.fields_are_updates) result.virtual_receiver_input = path;
            }
            if (static_reference != null and effect.static_reference == null)
                result.static_reference = static_reference;
        }

        if (effect.fields_are_updates) {
            for (effect.fields) |field| {
                const value = try self.substituteOutputInContext(field.value.*, override, context);
                result = try self.storeEffectProjection(result, &.{.{ .field = field.index }}, value);
            }
        } else if (effect.fields.len != 0) {
            const fields = try self.allocator.alloc(facts.OutputFieldEffect, effect.fields.len);
            for (effect.fields, 0..) |field, index| {
                const value = try self.allocator.create(facts.ValueEffect);
                value.* = try self.substituteOutputInContext(field.value.*, override, context);
                fields[index] = .{ .index = field.index, .value = value };
            }
            result.fields = fields;
        }
        if (effect.variants.len != 0) {
            const variants = try self.allocator.alloc(facts.OutputVariantEffect, effect.variants.len);
            for (effect.variants, 0..) |variant, index| {
                const value = try self.allocator.create(facts.ValueEffect);
                value.* = try self.substituteOutputInContext(variant.value.*, override, context);
                variants[index] = .{ .index = variant.index, .value = value };
            }
            result.variants = variants;
        }
        result.reference_relation = null;
        if (effect.reference_relation) |relation| {
            result.reference_relation = self.directInputReferenceRelation(function_id, relation, arguments, override);
            if (result.reference_relation == null and relation.source.projections.len != 0) {
                const mapped = try self.substituteReferenceObservationPath(function_id, relation.source, arguments, override);
                if (mapped.len == 1 and self.embeddedInputReference(function_id, mapped[0]))
                    result.reference_relation = .{ .source = mapped[0], .grade = relation.grade };
            }
            if (result.reference_relation == null and relation.source.storage_domain == null and relation.source.input_index < context.entries.len) {
                const replaced = if (override) |replacement| replacement.input_index == relation.source.input_index else false;
                if (!replaced) {
                    var selected = try context.effect(relation.source.input_index);
                    for (relation.source.projections, 0..) |projection, index| {
                        if (projection == .dereference) {
                            selected = if (index == 0) (try context.pointee(relation.source.input_index)) orelse facts.ValueEffect{} else .{};
                            continue;
                        }
                        selected = try self.projectValueEffect(selected, projection);
                    }
                    if (selected.reference_relation) |source| result.reference_relation = source.then(relation.grade);
                }
            }
        }
        result.concurrent_receiver = effect.concurrent_receiver;
        result.virtual_no_access = effect.virtual_no_access;
        if (effect.virtual_receiver_input) |path| {
            if (path.input_index < context.entries.len) {
                var selected = if (override) |replacement|
                    if (replacement.input_index == path.input_index) replacement.effect else try context.effect(path.input_index)
                else
                    try context.effect(path.input_index);
                for (path.projections) |projection| selected = try self.projectValueEffect(selected, projection);
                result.concurrent_receiver = selected.concurrent_receiver;
                result.virtual_receiver_input = selected.virtual_receiver_input;
                result.concurrent_receiver_inputs = selected.concurrent_receiver_inputs;
                result.virtual_no_access = selected.virtual_no_access;
            }
        }
        if (effect.concurrent_receiver_inputs.len != 0) {
            var required: facts.ValueEffect = .{ .concurrent_receiver = true };
            for (effect.concurrent_receiver_inputs) |path| {
                if (path.input_index >= context.entries.len) {
                    required = .{};
                    break;
                }
                var selected = if (override) |replacement|
                    if (replacement.input_index == path.input_index) replacement.effect else try context.effect(path.input_index)
                else
                    try context.effect(path.input_index);
                for (path.projections) |projection| selected = try self.projectValueEffect(selected, projection);
                required.concurrent_receiver_inputs = try self.joinReceiverRequirements(required, selected);
                required.concurrent_receiver = required.concurrent_receiver and selected.concurrent_receiver;
                if (!required.concurrent_receiver and required.concurrent_receiver_inputs.len == 0) break;
            }
            result.concurrent_receiver = required.concurrent_receiver;
            result.concurrent_receiver_inputs = required.concurrent_receiver_inputs;
        }
        result.owns_fresh_backing = effect.owns_fresh_backing and result.fresh_owned_roots.len == 1 and
            effect.fresh_owned_roots.len == 1 and result.fresh_owned_roots[0] == effect.fresh_owned_roots[0];
        if (forwarded_owner) |source| {
            if (!effect.reference_target_incomplete and effect.input_places.len == 0 and effect.input_place_values.len == 0 and
                effect.variants.len == 0 and result.fresh_owned_roots.len == 1 and result.fresh_owned_roots[0] == source)
                result.owns_fresh_backing = true;
        }
        result.observes_fresh_backing = effect.observes_fresh_backing and result.fresh_dependencies.len == 1 and
            effect.fresh_dependencies.len == 1 and result.fresh_dependencies[0] == effect.fresh_dependencies[0];
        if (effect.input_backing_observation) |path| {
            if (path.storage_domain == null and path.input_index < context.entries.len) {
                var selected = if (override) |replacement|
                    if (replacement.input_index == path.input_index) replacement.effect else try context.effect(path.input_index)
                else
                    try context.effect(path.input_index);
                for (path.projections) |projection| selected = try self.projectValueEffect(selected, projection);
                result.input_backing_observation = selected.input_backing_observation;
                if (selected.observes_fresh_backing and selected.fresh_dependencies.len == 1 and
                    result.fresh_dependencies.len == 1 and selected.fresh_dependencies[0] == result.fresh_dependencies[0])
                    result.observes_fresh_backing = true;
            }
        }
        // Extraction identifies the result as a whole. Auxiliary metadata
        // merged during substitution cannot invalidate the checked selector.
        if (effect.task_output) |selection| {
            const path = selection.receipt;
            if (context.snapshot == null and override == null and path.input_index < context.entries.len) {
                if (try self.transferArgumentPath(function_id, path, arguments[path.input_index].value)) |receipt|
                    result.task_output = try self.taskOutputSelection(.{ .receipt = receipt, .projection = selection.projection });
            }
        }
        if (effect.staged_output) |staged| {
            const value = try self.allocator.create(facts.ValueEffect);
            value.* = try self.substituteOutputInContext(staged.*, override, context);
            result.staged_output = value;
        }
        return result;
    }

    /// Substitute only an evaluated whole immutable reference input. Stored
    /// references and local aliases need separate stability evidence.
    fn directInputReferenceRelation(self: *Infer, function_id: graph_mod.GlobalFunctionId, relation: facts.ReferenceRelation, arguments: []const graph_mod.ValueField, override: ?SymbolicInputOverride) ?facts.ReferenceRelation {
        const source = relation.source;
        if (source.storage_domain != null or source.projections.len != 0 or source.input_index >= arguments.len) return null;
        if (override) |replacement| if (replacement.input_index == source.input_index) return null;
        const node = self.graph.node(arguments[source.input_index].value).content;
        if (node != .binding_use) return null;
        const binding = self.graph.binding(node.binding_use);
        if (binding.mutability != .constant or self.graph.semanticType(binding.ty) != .pointer) return null;
        const input = self.inputIndex(function_id, node.binding_use) orelse return null;
        return .{ .source = .{ .input_index = input }, .grade = relation.grade };
    }

    fn requiresOutputSubstitution(effect: facts.ValueEffect) bool {
        if (effect.task_output != null or effect.staged_output != null) return true;
        if (effect.virtual_receiver_input != null or effect.concurrent_receiver_inputs.len != 0) return true;
        // Sparse tag-only facts still need the existing normalization path.
        if (effect.reference_relation != null) return true;
        if (effect.known_choice_variant != null and effect.variants.len == 0) return true;
        inline for (.{
            "input_storage_authorizations", "input_domains",     "input_dependencies",             "input_storage_capabilities",  "input_acquisition_origins",
            "input_execution_receipts",     "input_places",      "input_generation_dependencies",  "input_captured_storages",     "input_receiver_values",
            "input_place_values",           "input_owned_roots", "opaque_generation_dependencies", "opaque_storage_dependencies",
        }) |field| if (@field(effect, field).len != 0) return true;
        for (effect.fresh_executions) |execution| if (requiresOutputSubstitution(execution.inputs.*)) return true;
        for (effect.domain_values) |domain| {
            if (requiresOutputSubstitution(domain.value.*)) return true;
            if (domain.required_reads) |reads| if (requiresOutputSubstitution(reads.*)) return true;
        }
        for (effect.fields) |field| if (requiresOutputSubstitution(field.value.*)) return true;
        for (effect.variants) |variant| if (requiresOutputSubstitution(variant.value.*)) return true;
        return false;
    }

    fn substitutePaths(
        self: *Infer,
        function_id: graph_mod.GlobalFunctionId,
        paths: []const facts.InputPath,
        arguments: []const graph_mod.ValueField,
    ) ![]const facts.InputPath {
        var result = std.array_list.Managed(facts.InputPath).init(self.allocator);
        for (paths) |path| {
            if (path.input_index >= arguments.len) continue;
            var direct = try self.inferInputPaths(function_id, arguments[path.input_index].value);
            for (path.projections) |projection| direct = try self.projectInputPaths(direct, projection);
            for (direct) |candidate| try appendInputPath(&result, candidate);
        }
        return result.toOwnedSlice();
    }

    fn projectArrayEffect(self: *Infer, effect: facts.ValueEffect, array_pointer: graph_mod.GlobalNodeId, projection: facts.Projection) !facts.ValueEffect {
        if (projection == .dynamic_index and effect.fields.len != 0) {
            const ty = self.graph.node(array_pointer).ty;
            const length = if (ty) |id| length: {
                const semantic = self.graph.resolvedSemanticType(id) orelse break :length null;
                const array = if (semantic == .pointer) semantic.pointer.child else id;
                break :length types.arrayLength(self.graph, array);
            } else null;
            return self.joinArrayElementEffects(effect, length);
        }
        return self.projectValueEffect(effect, projection);
    }

    fn joinArrayElementEffects(self: *Infer, effect: facts.ValueEffect, length: ?u64) !facts.ValueEffect {
        // Sparse summaries describe only represented elements. A runtime index
        // can also select an element with no proof, unless coverage is complete.
        var complete = length != null and length.? == effect.fields.len;
        var merged = effect.fields[0].value.*;
        for (effect.fields, 0..) |field, index| {
            complete = complete and field.index == index;
            if (index != 0) merged = try self.joinStorageAlternatives(null, merged, field.value.*);
        }
        if (!complete) merged = try self.joinStorageAlternatives(null, merged, .{});
        merged.foreign_storage = merged.foreign_storage or effect.foreign_storage;
        return merged;
    }

    fn taskOutputSelection(self: *Infer, selection: facts.TaskOutputSelection) !*const facts.TaskOutputSelection {
        const stored = try self.allocator.create(facts.TaskOutputSelection);
        stored.* = selection;
        return stored;
    }

    fn projectValueEffect(self: *Infer, effect: facts.ValueEffect, projection: facts.Projection) !facts.ValueEffect {
        if (projection == .variant) {
            if (effect.known_choice_variant) |known| if (known != projection.variant) return .{};
        }
        var result = try self.projectValueEffectStorage(effect, projection);
        if (effect.task_output) |selection| {
            if (projection != .dereference and projection != .dynamic_index) {
                result.task_output = try self.taskOutputSelection(.{
                    .receipt = selection.receipt,
                    .projection = try self.appendProjection(selection.projection, projection),
                });
            }
        }
        return result;
    }

    fn projectValueEffectStorage(self: *Infer, effect: facts.ValueEffect, projection: facts.Projection) !facts.ValueEffect {
        if (facts.representedProjection(effect, projection)) |child| return child;
        switch (projection) {
            .dynamic_index => {
                if (effect.fields.len != 0) return self.joinArrayElementEffects(effect, null);
            },
            .field, .static_index, .variant, .dereference => {},
        }
        var result = effect;
        result.task_output = null;
        result.staged_output = null;
        result.static_reference = null;
        result.observes_fresh_backing = false;
        if (result.input_backing_observation) |*path| {
            if (projection == .dereference or projection == .dynamic_index)
                result.input_backing_observation = null
            else
                path.projections = try self.appendProjection(path.projections, projection);
        }
        result.owns_fresh_backing = false;
        result.concurrent_receiver = false;
        result.virtual_no_access = &.{};
        if (result.virtual_receiver_input) |*path| {
            if (projection == .dereference or projection == .dynamic_index)
                result.virtual_receiver_input = null
            else
                path.projections = try self.appendProjection(path.projections, projection);
        } else if (effect.fields_are_updates and (projection == .field or projection == .static_index)) {
            if (projectedUpdateBase(effect)) |base| {
                // This slot was absent from the replacement set. Its receiver
                // identity is the same projection of the captured input.
                result.virtual_receiver_input = .{
                    .input_index = base.input_index,
                    .storage_domain = base.storage_domain,
                    .projections = try self.appendProjection(base.projections, projection),
                };
            }
        }
        if (result.concurrent_receiver_inputs.len != 0) {
            if (projection == .dereference or projection == .dynamic_index) {
                result.concurrent_receiver_inputs = &.{};
            } else {
                const paths = try self.allocator.dupe(facts.InputPath, result.concurrent_receiver_inputs);
                for (paths) |*path| path.projections = try self.appendProjection(path.projections, projection);
                result.concurrent_receiver_inputs = paths;
            }
        }
        // Projected contents are not the forwarded reference value.
        result.reference_relation = null;
        const dependencies = try self.allocator.alloc(facts.InputDependency, effect.input_dependencies.len);
        for (effect.input_dependencies, 0..) |dependency, index| {
            dependencies[index] = dependency;
            // Validity dependencies belong to the source lifetime, even when
            // selecting a field of the dependent value.
            if (!dependency.validity_only)
                dependencies[index].path.projections = try self.appendProjection(dependency.path.projections, projection);
        }
        result.input_dependencies = dependencies;
        result.input_storage_capabilities = try self.projectInputPaths(effect.input_storage_capabilities, projection);
        result.input_acquisition_origins = try self.projectInputPaths(effect.input_acquisition_origins, projection);
        result.input_storage_authorizations = try self.projectInputPaths(effect.input_storage_authorizations, projection);
        result.input_execution_receipts = try self.projectInputPaths(effect.input_execution_receipts, projection);
        result.input_places = try self.projectInputPaths(effect.input_places, projection);
        // Borrowed generations describe the source value's lifetime, not
        // storage selected by a projection of that value.
        result.input_place_values = try self.projectInputPaths(effect.input_place_values, projection);
        result.input_owned_roots = try self.projectInputPaths(effect.input_owned_roots, projection);
        result.fields = &.{};
        result.fields_are_updates = false;
        result.variants = &.{};
        result.known_choice_variant = null;
        return result;
    }

    fn projectInputPaths(self: *Infer, paths: []const facts.InputPath, projection: facts.Projection) ![]const facts.InputPath {
        const result = try self.allocator.alloc(facts.InputPath, paths.len);
        for (paths, 0..) |path, index| result[index] = .{
            .input_index = path.input_index,
            .storage_domain = path.storage_domain,
            .projections = try self.appendProjection(path.projections, projection),
        };
        return result;
    }

    fn appendProjection(self: *Infer, projections: []const facts.Projection, projection: facts.Projection) ![]const facts.Projection {
        const result = try self.allocator.alloc(facts.Projection, projections.len + 1);
        @memcpy(result[0..projections.len], projections);
        result[projections.len] = projection;
        return result;
    }

    fn unionFreshOrigins(self: *Infer, left: []const facts.FreshEffectSource, right: []const facts.FreshEffectSource) ![]const facts.FreshEffectSource {
        var result = std.array_list.Managed(facts.FreshEffectSource).init(self.allocator);
        for (left) |origin| try appendFresh(&result, origin);
        for (right) |origin| try appendFresh(&result, origin);
        return result.toOwnedSlice();
    }

    fn mergeRegionReads(self: *Infer, left: ?*const facts.ValueEffect, right: ?*const facts.ValueEffect) anyerror!?*const facts.ValueEffect {
        const a = left orelse return right;
        const b = right orelse return left;
        if (a == b or summaries.valueEffectEql(a.*, b.*)) return left;
        const merged = try self.allocator.create(facts.ValueEffect);
        merged.* = try self.mergeValueEffects(a.*, b.*);
        return merged;
    }

    fn retainStorageAuthorization(self: *Infer, result: *facts.ValueEffect, source: facts.ValueEffect) anyerror!bool {
        result.storage_capability_incomplete = result.storage_capability_incomplete or source.storage_capability_incomplete;
        result.input_storage_authorizations = try self.union_input_paths(result.input_storage_authorizations, source.input_storage_authorizations);
        result.input_storage_authorizations = try self.union_input_paths(result.input_storage_authorizations, source.input_storage_capabilities);
        var represented = source.fresh_storage_capabilities.len != 0 or source.input_storage_capabilities.len != 0 or source.input_storage_authorizations.len != 0;
        for (source.input_dependencies) |dependency| if (!dependency.validity_only) {
            result.input_storage_authorizations = try self.union_input_paths(result.input_storage_authorizations, &.{dependency.path});
            represented = true;
        };
        if (!represented) for (source.fields) |field| {
            if (try self.retainStorageAuthorization(result, field.value.*)) represented = true;
        };
        return represented;
    }

    fn mayCarryStoragePermission(self: *Infer, ty: ?graph_mod.GlobalTypeId, effect: facts.ValueEffect) bool {
        // A place-value recipe can forward an acquisition through a native
        // address. A copied Bool or Int32 is only a value at that place.
        const place_can_carry = if (ty) |id| switch (self.graph.semanticType(id)) {
            .builtin => |builtin| switch (builtin) {
                .Bool, .Int8, .UInt8, .Int16, .UInt16, .Int32, .UInt32, .Int64, .UInt64, .Float16, .Float32, .Float64 => false,
                else => true,
            },
            else => true,
        } else true;
        if (effect.input_storage_capabilities.len != 0 or effect.fresh_storage_capabilities.len != 0 or
            (place_can_carry and effect.input_place_values.len != 0)) return true;
        for (effect.input_dependencies) |dependency| if (!dependency.validity_only) return true;
        return false;
    }

    fn explicitFieldEffect(value: facts.ValueEffect, index: u32) facts.ValueEffect {
        for (value.fields) |field| if (field.index == index) return field.value.*;
        return .{};
    }

    /// A join of alternative values differs from aggregating independent fields.
    /// Possible capability identities remain useful for consumption checks, but
    /// cannot prove presence if another returning alternative has no evidence.
    fn joinStorageAlternatives(self: *Infer, value_type: ?graph_mod.GlobalTypeId, left: facts.ValueEffect, right: facts.ValueEffect) anyerror!facts.ValueEffect {
        if (summaries.valueEffectEql(left, right)) return left;
        // Collect projection keys without composing their contents. Each
        // child needs exactly one recursive join with both alternatives.
        var result = try self.combineValueEffects(left, right, .collect_children);
        // Staged access evidence describes an occupied result slot. A join
        // can retain it only when both alternatives describe the same facts.
        if (left.staged_output) |output| if (right.staged_output) |other| {
            if (summaries.valueEffectEql(output.*, other.*)) result.staged_output = output;
        };
        // An unwritten field still comes from the moved input. Preserve a
        // sparse update across alternatives only when they agree on that base.
        if (left.fields_are_updates or right.fields_are_updates) {
            if (projectedUpdateBase(left)) |base| {
                if (projectedUpdateBase(right)) |other|
                    result.fields_are_updates = base.eql(other);
            }
        }
        // An alternative can have no payload facts and still return any tag.
        // Only matching discriminants justify excluding other cases.
        result.known_choice_variant = if (left.known_choice_variant == right.known_choice_variant)
            left.known_choice_variant
        else
            null;
        const reference_value = if (value_type) |ty| self.graph.semanticType(ty) == .pointer else true;
        if (reference_value and (left.static_reference != right.static_reference or
            hasReferenceTargetRecipe(left) != hasReferenceTargetRecipe(right)))
            result.reference_target_incomplete = true;
        // A universal relation survives only when every alternative agrees on
        // its source. Strength can weaken, but a missing source never becomes
        // an empty alternative or a proof of separation.
        result.reference_relation = facts.ReferenceRelation.common(left.reference_relation, right.reference_relation);
        if (result.fields.len == 0 and result.variants.len == 0 and
            self.mayCarryStoragePermission(value_type, left) != self.mayCarryStoragePermission(value_type, right))
            result.storage_capability_incomplete = true;
        if (result.fields.len == 0 and result.variants.len == 0) {
            _ = try self.retainStorageAuthorization(&result, left);
            _ = try self.retainStorageAuthorization(&result, right);
        }
        const fields = try self.allocator.dupe(facts.OutputFieldEffect, result.fields);
        for (fields) |*child| {
            const element = if (value_type) |ty| types.arrayElement(self.graph, ty) else null;
            const record_fields = if (value_type) |ty| types.fields(self.graph, ty) else null;
            const child_type: ?graph_mod.GlobalTypeId = element orelse if (record_fields) |range|
                (if (child.index < range.len) self.graph.fields.items[range.start + child.index].ty else null)
            else
                null;
            const projection: ?facts.Projection = if (element != null)
                .{ .static_index = child.index }
            else if (child_type != null or result.fields_are_updates)
                .{ .field = child.index }
            else
                null;
            // Unknown layouts may retain explicit child facts, but cannot
            // invent a field path for a symbolic array (or the reverse).
            const a = if (projection) |selected| try self.projectValueEffect(left, selected) else explicitFieldEffect(left, child.index);
            const b = if (projection) |selected| try self.projectValueEffect(right, selected) else explicitFieldEffect(right, child.index);
            const value = try self.allocator.create(facts.ValueEffect);
            value.* = try self.joinStorageAlternatives(child_type, a, b);
            child.value = value;
        }
        result.fields = fields;
        const variants = try self.allocator.dupe(facts.OutputVariantEffect, result.variants);
        for (variants) |*child| {
            const projection: facts.Projection = .{ .variant = child.index };
            const excludes_left = if (left.known_choice_variant) |known| known != child.index else false;
            const excludes_right = if (right.known_choice_variant) |known| known != child.index else false;
            if (excludes_left or excludes_right) {
                const payload = try self.allocator.create(facts.ValueEffect);
                payload.* = if (excludes_left and excludes_right)
                    .{}
                else
                    try self.projectValueEffect(if (excludes_left) right else left, projection);
                child.value = payload;
                continue;
            }
            const left_payload = try self.projectValueEffect(left, projection);
            const right_payload = try self.projectValueEffect(right, projection);
            const variants_range = if (value_type) |ty| types.variants(self.graph, ty) else null;
            const child_type: ?graph_mod.GlobalTypeId = if (variants_range) |range|
                (if (child.index < range.len) self.graph.variants.items[range.start + child.index].payload_type else null)
            else
                null;
            const value = try self.allocator.create(facts.ValueEffect);
            value.* = try self.joinStorageAlternatives(child_type, left_payload, right_payload);
            child.value = value;
        }
        result.variants = variants;
        return result;
    }

    fn projectedUpdateBase(effect: facts.ValueEffect) ?facts.InputPath {
        if (effect.input_dependencies.len != 1) return null;
        const dependency = effect.input_dependencies[0];
        if (!dependency.transfers_ownership or dependency.validity_only) return null;
        if (effect.fields_are_updates) return dependency.path;
        const original = effect.virtual_receiver_input orelse return null;
        return if (effect.fields.len == 0 and original.eql(dependency.path)) original else null;
    }

    fn mergeValueEffects(self: *Infer, left: facts.ValueEffect, right: facts.ValueEffect) !facts.ValueEffect {
        return self.combineValueEffects(left, right, .compose_children);
    }

    const ChildCombination = enum { compose_children, collect_children };

    fn combineValueEffects(self: *Infer, left: facts.ValueEffect, right: facts.ValueEffect, children: ChildCombination) anyerror!facts.ValueEffect {
        // Effect union is idempotent. Keep immutable facts shared on stable
        // branches and fixed-point reevaluations instead of rebuilding them.
        if (summaries.valueEffectEql(left, right)) return left;
        var input_domains = std.array_list.Managed(facts.InputDomain).init(self.allocator);
        for (left.input_domains) |domain| try appendDomain(&input_domains, domain);
        for (right.input_domains) |domain| try appendDomain(&input_domains, domain);
        var domain_values = std.array_list.Managed(facts.OutputDomainEffect).init(self.allocator);
        for (left.domain_values) |domain| try domain_values.append(domain);
        for (right.domain_values) |domain| {
            var found = false;
            for (domain_values.items) |*existing| if (existing.domain_index == domain.domain_index) {
                const value = try self.allocator.create(facts.ValueEffect);
                value.* = try self.mergeValueEffects(existing.value.*, domain.value.*);
                existing.value = value;
                existing.required_reads = try self.mergeRegionReads(existing.required_reads, domain.required_reads);
                found = true;
                break;
            };
            if (!found) try domain_values.append(domain);
        }
        var dependencies = std.array_list.Managed(facts.InputDependency).init(self.allocator);
        for (left.input_dependencies) |value| try appendInputDependency(&dependencies, value);
        for (right.input_dependencies) |value| try appendInputDependency(&dependencies, value);
        var input_places = std.array_list.Managed(facts.InputPath).init(self.allocator);
        for (left.input_places) |value| try appendInputPath(&input_places, value);
        for (right.input_places) |value| try appendInputPath(&input_places, value);
        var input_generations = std.array_list.Managed(facts.InputPath).init(self.allocator);
        for (left.input_generation_dependencies) |value| try appendInputPath(&input_generations, value);
        for (right.input_generation_dependencies) |value| try appendInputPath(&input_generations, value);
        var receiver_values = std.array_list.Managed(facts.InputPath).init(self.allocator);
        for (left.input_receiver_values) |value| try appendInputPath(&receiver_values, value);
        for (right.input_receiver_values) |value| try appendInputPath(&receiver_values, value);
        var captured_storages = std.array_list.Managed(facts.CapturedStorage).init(self.allocator);
        for (left.input_captured_storages) |value| try appendCapturedStorage(&captured_storages, value);
        for (right.input_captured_storages) |value| try appendCapturedStorage(&captured_storages, value);
        var input_place_values = std.array_list.Managed(facts.InputPath).init(self.allocator);
        for (left.input_place_values) |value| try appendInputPath(&input_place_values, value);
        for (right.input_place_values) |value| try appendInputPath(&input_place_values, value);
        var input_owned_roots = std.array_list.Managed(facts.InputPath).init(self.allocator);
        for (left.input_owned_roots) |value| try appendInputPath(&input_owned_roots, value);
        for (right.input_owned_roots) |value| try appendInputPath(&input_owned_roots, value);
        var opaque_generations = std.array_list.Managed(facts.InputPath).init(self.allocator);
        for (left.opaque_generation_dependencies) |value| try appendInputPath(&opaque_generations, value);
        for (right.opaque_generation_dependencies) |value| try appendInputPath(&opaque_generations, value);
        var opaque_storages = std.array_list.Managed(facts.InputPath).init(self.allocator);
        for (left.opaque_storage_dependencies) |value| try appendInputPath(&opaque_storages, value);
        for (right.opaque_storage_dependencies) |value| try appendInputPath(&opaque_storages, value);
        var fresh_dependencies = std.array_list.Managed(facts.FreshEffectSource).init(self.allocator);
        for (left.fresh_dependencies) |value| try appendFresh(&fresh_dependencies, value);
        for (right.fresh_dependencies) |value| try appendFresh(&fresh_dependencies, value);
        var fresh_owned = std.array_list.Managed(facts.FreshEffectSource).init(self.allocator);
        for (left.fresh_owned_roots) |value| try appendFresh(&fresh_owned, value);
        for (right.fresh_owned_roots) |value| try appendFresh(&fresh_owned, value);
        var fresh_capabilities = std.array_list.Managed(facts.FreshEffectSource).init(self.allocator);
        for (left.fresh_storage_capabilities) |value| try appendFresh(&fresh_capabilities, value);
        for (right.fresh_storage_capabilities) |value| try appendFresh(&fresh_capabilities, value);

        var fields = std.array_list.Managed(facts.OutputFieldEffect).init(self.allocator);
        for (left.fields) |left_field| {
            var value = left_field.value;
            if (children == .compose_children) for (right.fields) |right_field| {
                if (right_field.index != left_field.index) continue;
                const stored = try self.allocator.create(facts.ValueEffect);
                stored.* = try self.mergeValueEffects(value.*, right_field.value.*);
                value = stored;
                break;
            };
            try fields.append(.{ .index = left_field.index, .value = value });
        }
        for (right.fields) |right_field| {
            var found = false;
            for (left.fields) |left_field| if (left_field.index == right_field.index) {
                found = true;
                break;
            };
            if (!found) try fields.append(right_field);
        }

        var variants = std.array_list.Managed(facts.OutputVariantEffect).init(self.allocator);
        for (left.variants) |left_variant| {
            var value = left_variant.value;
            if (children == .compose_children) for (right.variants) |right_variant| {
                if (right_variant.index != left_variant.index) continue;
                const stored = try self.allocator.create(facts.ValueEffect);
                stored.* = try self.mergeValueEffects(value.*, right_variant.value.*);
                value = stored;
                break;
            };
            try variants.append(.{ .index = left_variant.index, .value = value });
        }
        for (right.variants) |right_variant| {
            var found = false;
            for (left.variants) |left_variant| if (left_variant.index == right_variant.index) {
                found = true;
                break;
            };
            if (!found) try variants.append(right_variant);
        }

        return .{
            .task_output = facts.TaskOutputSelection.common(left.task_output, right.task_output),
            .static_reference = if (left.static_reference == right.static_reference) left.static_reference else null,
            .input_backing_observation = if (left.input_backing_observation) |path| blk: {
                const other = right.input_backing_observation orelse break :blk null;
                break :blk if (path.eql(other)) path else null;
            } else null,
            .owns_fresh_backing = left.owns_fresh_backing and right.owns_fresh_backing and fresh_owned.items.len == 1,
            .observes_fresh_backing = left.observes_fresh_backing and right.observes_fresh_backing and fresh_dependencies.items.len == 1,
            .concurrent_receiver = left.concurrent_receiver and right.concurrent_receiver,
            .concurrent_receiver_inputs = if (left.virtual_receiver_input != null and right.virtual_receiver_input != null and
                left.virtual_receiver_input.?.eql(right.virtual_receiver_input.?))
                &.{}
            else
                try self.joinReceiverRequirements(left, right),
            .virtual_no_access = try facts.commonVirtualNoAccess(self.allocator, left.virtual_no_access, right.virtual_no_access),
            .virtual_receiver_input = if (left.virtual_receiver_input) |input|
                if (right.virtual_receiver_input) |other|
                    if (self.inputPathEqual(input, other)) input else null
                else
                    null
            else
                null,
            .explicit_dependency = left.explicit_dependency or right.explicit_dependency,
            .input_dependencies = try dependencies.toOwnedSlice(),
            .input_storage_capabilities = try self.union_input_paths(left.input_storage_capabilities, right.input_storage_capabilities),
            .input_acquisition_origins = try self.union_input_paths(left.input_acquisition_origins, right.input_acquisition_origins),
            .fresh_acquisition_origins = try self.unionFreshOrigins(left.fresh_acquisition_origins, right.fresh_acquisition_origins),
            .input_execution_receipts = try self.union_input_paths(left.input_execution_receipts, right.input_execution_receipts),
            .fresh_executions = try self.mergeFreshExecutions(left.fresh_executions, right.fresh_executions),
            .input_places = try input_places.toOwnedSlice(),
            .input_generation_dependencies = try input_generations.toOwnedSlice(),
            .input_captured_storages = try captured_storages.toOwnedSlice(),
            .input_receiver_values = try receiver_values.toOwnedSlice(),
            .input_place_values = try input_place_values.toOwnedSlice(),
            .input_owned_roots = try input_owned_roots.toOwnedSlice(),
            .input_domains = try input_domains.toOwnedSlice(),
            .domain_values = try domain_values.toOwnedSlice(),
            .opaque_generation_dependencies = try opaque_generations.toOwnedSlice(),
            .opaque_storage_dependencies = try opaque_storages.toOwnedSlice(),
            .fields = try fields.toOwnedSlice(),
            .variants = try variants.toOwnedSlice(),
            .known_choice_variant = if (left.variants.len == 0)
                right.known_choice_variant
            else if (right.variants.len == 0)
                left.known_choice_variant
            else if (left.known_choice_variant == right.known_choice_variant)
                left.known_choice_variant
            else
                null,
            .fresh_dependencies = try fresh_dependencies.toOwnedSlice(),
            .fresh_cleanup_obligation = left.fresh_cleanup_obligation or right.fresh_cleanup_obligation,
            .fresh_owned_roots = try fresh_owned.toOwnedSlice(),
            .integer_address = left.integer_address or right.integer_address,
            .foreign_storage = left.foreign_storage or right.foreign_storage,
            .storage_capability_incomplete = left.storage_capability_incomplete or right.storage_capability_incomplete,
            .reference_target_incomplete = left.reference_target_incomplete or right.reference_target_incomplete,
            .input_storage_authorizations = try self.union_input_paths(left.input_storage_authorizations, right.input_storage_authorizations),
            .fresh_storage_capabilities = try fresh_capabilities.toOwnedSlice(),
            .unavailable_fresh_storage = try self.merge_unavailable_fresh_storage(left.unavailable_fresh_storage, right.unavailable_fresh_storage),
        };
    }

    fn withOwnershipTransfer(self: *Infer, effect: facts.ValueEffect) !facts.ValueEffect {
        var result = effect;
        const dependencies = try self.allocator.dupe(facts.InputDependency, effect.input_dependencies);
        // A move transfers contained owners, not the resources borrowed solely
        // to keep the value alive (including anchors retained by derived views).
        for (dependencies) |*dependency| if (!dependency.validity_only) {
            dependency.transfers_ownership = true;
        };
        result.input_dependencies = dependencies;
        return result;
    }

    fn withoutOwnershipTransfer(self: *Infer, effect: facts.ValueEffect) !facts.ValueEffect {
        var result = effect;
        const dependencies = try self.allocator.dupe(facts.InputDependency, effect.input_dependencies);
        for (dependencies) |*dependency| dependency.transfers_ownership = false;
        result.input_dependencies = dependencies;
        return result;
    }

    /// Retain the input's lifetime without claiming its referent as the output's
    /// referent. Raw-address establishment chooses the latter independently.
    fn validityOnlyEffect(self: *Infer, effect: facts.ValueEffect) !facts.ValueEffect {
        var dependencies = std.array_list.Managed(facts.InputDependency).init(self.allocator);
        for (effect.input_dependencies) |dependency| {
            try appendInputDependency(&dependencies, .{ .path = dependency.path, .validity_only = true });
        }
        // A loaded anchor field contributes its stored reference lifetime,
        // rather than only the generation of the field containing it.
        for (effect.input_place_values) |path| try appendInputDependency(&dependencies, .{ .path = path, .validity_only = true });
        var generations = std.array_list.Managed(facts.InputPath).init(self.allocator);
        for (effect.input_generation_dependencies) |path| try appendInputPath(&generations, path);
        for (effect.input_places) |path| try appendInputPath(&generations, path);
        return .{
            .input_domains = effect.input_domains,
            .explicit_dependency = effect.explicit_dependency,
            .input_dependencies = try dependencies.toOwnedSlice(),
            .input_generation_dependencies = try generations.toOwnedSlice(),
            .input_captured_storages = effect.input_captured_storages,
            .input_receiver_values = effect.input_receiver_values,
            .input_owned_roots = effect.input_owned_roots,
            .opaque_generation_dependencies = effect.opaque_generation_dependencies,
            .opaque_storage_dependencies = effect.opaque_storage_dependencies,
            .fresh_dependencies = effect.fresh_dependencies,
        };
    }

    fn choiceValueEffect(self: *Infer, variant_index: u32, payload: facts.ValueEffect) !facts.ValueEffect {
        const variants = try self.allocator.alloc(facts.OutputVariantEffect, 1);
        const value = try self.allocator.create(facts.ValueEffect);
        value.* = payload;
        variants[0] = .{ .index = variant_index, .value = value };
        return .{ .variants = variants, .known_choice_variant = variant_index };
    }

    fn inputValueEffect(self: *Infer, input_index: u32, projections: []const facts.Projection) !facts.ValueEffect {
        const dependencies = try self.allocator.alloc(facts.InputDependency, 1);
        dependencies[0] = .{ .path = .{ .input_index = input_index, .projections = projections } };
        return .{
            .input_dependencies = dependencies,
            .input_execution_receipts = try self.oneInputPath(input_index, projections),
        };
    }

    fn oneInputPath(self: *Infer, input_index: u32, projections: []const facts.Projection) ![]const facts.InputPath {
        const result = try self.allocator.alloc(facts.InputPath, 1);
        result[0] = .{ .input_index = input_index, .projections = projections };
        return result;
    }

    /// Symbolic transfer for one primitive invocation, with call-site identity.
    pub fn primitiveValueEffect(self: *Infer, primitive: primitives.SafetyPrimitive, source: facts.FreshEffectSource, callee: ?graph_mod.GlobalFunctionId) !facts.ValueEffect {
        return switch (primitive_transfer.forPrimitive(primitive).value) {
            .reference_copy => blk: {
                var result = try self.withoutOwnershipTransfer(try self.inputValueEffect(0, &.{}));
                if (callee) |id| result.reference_relation = self.primitiveReferenceRelation(self.graph.function(id));
                break :blk result;
            },
            // Views retain the base lifetime, not an unchanged slot or extent.
            .reference_view => blk: {
                var result = if (callee != null and primitive_transfer.preservesReferenceStorage(self.graph, self.graph.function(callee.?)))
                    try self.withoutOwnershipTransfer(try self.inputValueEffect(0, &.{}))
                else
                    try self.validityOnlyEffect(try self.inputValueEffect(0, &.{}));
                if (callee) |id| result.reference_relation = self.primitiveReferenceRelation(self.graph.function(id));
                break :blk result;
            },
            .allocation_slot => primitive_transfer.AllocationSlotTransfer.effect,
            .restrict_reference, .depend_on => |transfer| blk: {
                var result = try self.mergeValueEffects(
                    if (transfer == .depend_on)
                        try self.inputValueEffect(0, &.{})
                    else
                        try self.withoutOwnershipTransfer(try self.inputValueEffect(0, &.{})),
                    try self.validityOnlyEffect(try self.inputValueEffect(1, &.{})),
                );
                result.explicit_dependency = transfer == .depend_on;
                if (callee) |id| result.reference_relation = self.primitiveReferenceRelation(self.graph.function(id));
                break :blk result;
            },
            .empty, .relocate, .opaque_move, .opaque_relocate, .opaque_drop, .opaque_mark_empty, .execution_lend, .execution_complete, .execution_input => .{},
            .inherited_reference, .inherited_storage => self.validityOnlyEffect(try self.inputValueEffect(1, &.{})),
            .allocation => self.ownedAllocationEffect(source, callee orelse return error.InvalidAllocationPrimitive),
            .raw_storage => .{ .foreign_storage = true, .fresh_storage_capabilities = try self.oneFresh(source) },
            .opaque_move_out => .{
                .opaque_storage_dependencies = try self.oneInputPath(0, &.{}),
                .fresh_owned_roots = try self.oneFresh(source),
            },
        };
    }

    fn ownedAllocationEffect(self: *Infer, source: facts.FreshEffectSource, callee: graph_mod.GlobalFunctionId) !facts.ValueEffect {
        // Keep this structural effect in the same order as Allocation. Raw
        // data carries the fresh lifetime. A backing-region anchor is copied
        // from the input without transferring ownership from the allocator.
        const shape = primitive_transfer.AllocationTransfer;
        const layout = try shape.resultFields(self.graph, callee);
        const fields = try self.allocator.alloc(facts.OutputFieldEffect, layout.len);
        const empty = try self.allocator.create(facts.ValueEffect);
        empty.* = .{};
        for (fields, 0..) |*field, index| field.* = .{ .index = @intCast(index), .value = empty };
        const data = try self.allocator.create(facts.ValueEffect);
        data.* = .{ .fresh_dependencies = try self.oneFresh(source), .input_acquisition_origins = try self.oneInputPath(shape.origin_input, &.{}) };
        fields[shape.data_field].value = data;
        if (@import("../global/c_abi.zig").isRawPointer(self.graph, self.graph.fields.items[layout.start + shape.data_field].ty)) {
            const address = try self.allocator.create(facts.ValueEffect);
            address.* = data.*;
            address.observes_fresh_backing = true;
            const raw = try self.allocator.create(facts.ValueEffect);
            raw.* = data.*;
            raw.fields = try self.allocator.dupe(facts.OutputFieldEffect, &.{.{ .index = 0, .value = address }});
            fields[shape.data_field].value = raw;
        }
        // The private release address observes the same acquisition. Its
        // provenance grants neither another receipt nor release authority.
        if (fields.len > shape.storage_address_field) fields[shape.storage_address_field].value = data;
        if (fields.len > shape.backing_reference_field) {
            const observation = try self.allocator.create(facts.ValueEffect);
            observation.* = data.*;
            observation.observes_fresh_backing = true;
            const payload = try self.allocator.create(facts.ValueEffect);
            payload.* = .{ .fields = try self.allocator.dupe(facts.OutputFieldEffect, &.{.{ .index = 0, .value = observation }}) };
            const backing = try self.allocator.create(facts.ValueEffect);
            backing.* = .{ .variants = try self.allocator.dupe(facts.OutputVariantEffect, &.{.{ .index = 1, .value = payload }}) };
            fields[shape.backing_reference_field].value = backing;
        }
        for (shape.borrowed_fields) |borrowed| {
            const value = try self.allocator.create(facts.ValueEffect);
            value.* = try self.withoutOwnershipTransfer(try self.inputValueEffect(borrowed.input, &.{}));
            if (borrowed.field == shape.deallocator_field)
                value.virtual_receiver_input = .{ .input_index = borrowed.input };
            fields[borrowed.field].value = value;
        }
        return .{ .fresh_owned_roots = try self.oneFresh(source), .owns_fresh_backing = true, .fields = fields };
    }

    fn oneFresh(self: *Infer, source: facts.FreshEffectSource) ![]const facts.FreshEffectSource {
        const result = try self.allocator.alloc(facts.FreshEffectSource, 1);
        result[0] = source;
        return result;
    }

    fn rebaseFreshSources(self: *Infer, effect: facts.ValueEffect, call_node: graph_mod.GlobalNodeId) !facts.ValueEffect {
        if (!hasFreshSources(effect)) return effect;
        var result = effect;
        result.fresh_dependencies = try self.rebaseFreshSlice(effect.fresh_dependencies, call_node);
        const executions = try self.allocator.alloc(facts.FreshExecution, effect.fresh_executions.len);
        for (effect.fresh_executions, executions) |execution, *mapped| {
            const inputs = try self.allocator.create(facts.ValueEffect);
            inputs.* = try self.rebaseFreshSources(execution.inputs.*, call_node);
            mapped.* = .{ .source = (try self.rebaseFreshSlice(&.{execution.source}, call_node))[0], .input_type = execution.input_type, .transfers_custody = execution.transfers_custody, .result = execution.result, .inputs = inputs };
        }
        result.fresh_executions = executions;
        result.fresh_owned_roots = try self.rebaseFreshSlice(effect.fresh_owned_roots, call_node);
        result.fresh_storage_capabilities = try self.rebaseFreshSlice(effect.fresh_storage_capabilities, call_node);
        result.fresh_acquisition_origins = try self.rebaseFreshSlice(effect.fresh_acquisition_origins, call_node);
        const unavailable = try self.allocator.alloc(facts.FreshStorageCapabilityState, effect.unavailable_fresh_storage.len);
        for (effect.unavailable_fresh_storage, 0..) |entry, index| {
            unavailable[index] = entry;
            unavailable[index].source = (try self.rebaseFreshSlice(&.{entry.source}, call_node))[0];
        }
        result.unavailable_fresh_storage = unavailable;
        if (effect.fields.len != 0) {
            const fields = try self.allocator.alloc(facts.OutputFieldEffect, effect.fields.len);
            for (effect.fields, 0..) |field, index| {
                const value = try self.allocator.create(facts.ValueEffect);
                value.* = try self.rebaseFreshSources(field.value.*, call_node);
                fields[index] = .{ .index = field.index, .value = value };
            }
            result.fields = fields;
        }
        if (effect.variants.len != 0) {
            const variants = try self.allocator.alloc(facts.OutputVariantEffect, effect.variants.len);
            for (effect.variants, 0..) |variant, index| {
                const value = try self.allocator.create(facts.ValueEffect);
                value.* = try self.rebaseFreshSources(variant.value.*, call_node);
                variants[index] = .{ .index = variant.index, .value = value };
            }
            result.variants = variants;
        }
        return result;
    }

    fn hasFreshSources(effect: facts.ValueEffect) bool {
        if (effect.fresh_executions.len != 0 or effect.fresh_dependencies.len != 0 or effect.fresh_owned_roots.len != 0 or
            effect.fresh_storage_capabilities.len != 0 or effect.fresh_acquisition_origins.len != 0 or effect.unavailable_fresh_storage.len != 0) return true;
        for (effect.fields) |field| if (hasFreshSources(field.value.*)) return true;
        for (effect.variants) |variant| if (hasFreshSources(variant.value.*)) return true;
        return false;
    }

    fn mergeFreshExecutions(self: *Infer, left: []const facts.FreshExecution, right: []const facts.FreshExecution) anyerror![]const facts.FreshExecution {
        var result = std.array_list.Managed(facts.FreshExecution).init(self.allocator);
        try result.appendSlice(left);
        for (right) |entry| {
            var found = false;
            for (result.items) |*existing| if (existing.source == entry.source and existing.input_type == entry.input_type and existing.transfers_custody == entry.transfers_custody) {
                const inputs = try self.allocator.create(facts.ValueEffect);
                // These are possible snapshots of one submission. In
                // particular a missing child in one snapshot cannot inherit
                // the other snapshot's transfer or cleanup guarantee.
                inputs.* = try self.joinStorageAlternatives(@enumFromInt(entry.input_type), existing.inputs.*, entry.inputs.*);
                if (!summaries.executionResultEql(existing.result, entry.result)) existing.result = .unavailable;
                existing.inputs = inputs;
                found = true;
                break;
            };
            if (!found) try result.append(entry);
        }
        return result.toOwnedSlice();
    }

    fn receiverRequirements(effect: *const facts.ValueEffect) ?[]const facts.InputPath {
        if (effect.concurrent_receiver) return &.{};
        if (effect.concurrent_receiver_inputs.len != 0) return effect.concurrent_receiver_inputs;
        if (effect.virtual_receiver_input) |*path| return @as(*const [1]facts.InputPath, path);
        return null;
    }

    fn joinReceiverRequirements(self: *Infer, left: facts.ValueEffect, right: facts.ValueEffect) ![]const facts.InputPath {
        const first = receiverRequirements(&left) orelse return &.{};
        const second = receiverRequirements(&right) orelse return &.{};
        var paths: [8]facts.InputPath = undefined;
        var count: usize = 0;
        for ([_][]const facts.InputPath{ first, second }) |alternatives| {
            for (alternatives) |path| {
                for (paths[0..count]) |existing| {
                    if (existing.eql(path)) break;
                } else {
                    if (count == paths.len) return &.{};
                    paths[count] = path;
                    count += 1;
                }
            }
        }
        return self.allocator.dupe(facts.InputPath, paths[0..count]);
    }

    fn union_input_paths(self: *Infer, left: []const facts.InputPath, right: []const facts.InputPath) ![]const facts.InputPath {
        var paths = std.array_list.Managed(facts.InputPath).init(self.allocator);
        for (left) |path| try appendInputPath(&paths, path);
        for (right) |path| try appendInputPath(&paths, path);
        return paths.toOwnedSlice();
    }

    fn scalar_storage_effect(self: *Infer, effect: facts.ValueEffect) !facts.ValueEffect {
        var paths = std.array_list.Managed(facts.InputPath).init(self.allocator);
        for (effect.input_storage_capabilities) |path| try appendInputPath(&paths, path);
        for (effect.input_dependencies) |dependency| if (!dependency.validity_only) {
            try appendInputPath(&paths, dependency.path);
        };
        for (effect.input_place_values) |path| try appendInputPath(&paths, path);
        return .{
            .input_storage_capabilities = try paths.toOwnedSlice(),
            .input_acquisition_origins = effect.input_acquisition_origins,
            .input_execution_receipts = effect.input_execution_receipts,
            .fresh_executions = effect.fresh_executions,
            .fresh_storage_capabilities = effect.fresh_storage_capabilities,
            .fresh_acquisition_origins = effect.fresh_acquisition_origins,
            .unavailable_fresh_storage = effect.unavailable_fresh_storage,
            .integer_address = effect.integer_address,
            .foreign_storage = effect.foreign_storage,
            .storage_capability_incomplete = effect.storage_capability_incomplete,
            .input_storage_authorizations = effect.input_storage_authorizations,
        };
    }

    fn scalar_read_effect(self: *Infer, effect: facts.ValueEffect) anyerror!facts.ValueEffect {
        var result = try self.scalar_storage_effect(effect);
        // Reading numeric contents grants no ownership or validity relation,
        // but retains the copied discriminant and the paths to nested choices.
        result.known_choice_variant = effect.known_choice_variant;
        const fields = try self.allocator.alloc(facts.OutputFieldEffect, effect.fields.len);
        for (effect.fields, fields) |field, *projected| {
            const value = try self.allocator.create(facts.ValueEffect);
            value.* = try self.scalar_read_effect(field.value.*);
            projected.* = .{ .index = field.index, .value = value };
        }
        result.fields = fields;
        const variants = try self.allocator.alloc(facts.OutputVariantEffect, effect.variants.len);
        for (effect.variants, variants) |variant, *projected| {
            const value = try self.allocator.create(facts.ValueEffect);
            value.* = try self.scalar_read_effect(variant.value.*);
            projected.* = .{ .index = variant.index, .value = value };
        }
        result.variants = variants;
        return result;
    }

    /// Only the alternative-aware return flow can publish nested must facts.
    /// The caller has ruled out unknown effects and externally visible writes.
    fn overlayReturnedReferenceRelations(self: *Infer, function_id: graph_mod.GlobalFunctionId, destination: facts.ValueEffect, origin: facts.ValueEffect, ty: graph_mod.GlobalTypeId) anyerror!facts.ValueEffect {
        var result = destination;
        if (self.graph.semanticType(ty) == .pointer) {
            result.reference_relation = null;
            if (origin.reference_relation) |relation| {
                if (self.embeddedInputReference(function_id, relation.source)) result.reference_relation = relation;
            }
            return result;
        }
        if (types.fields(self.graph, ty)) |fields| {
            const children = try self.allocator.alloc(facts.OutputFieldEffect, destination.fields.len);
            for (destination.fields, children) |field, *child| {
                if (field.index >= fields.len) {
                    child.* = field;
                    continue;
                }
                const value = try self.allocator.create(facts.ValueEffect);
                value.* = try self.overlayReturnedReferenceRelations(function_id, field.value.*, try self.projectValueEffect(origin, .{ .field = field.index }), self.graph.fields.items[fields.start + field.index].ty);
                child.* = .{ .index = field.index, .value = value };
            }
            result.fields = children;
        }
        if (types.variants(self.graph, ty)) |variants| {
            const children = try self.allocator.alloc(facts.OutputVariantEffect, destination.variants.len);
            for (destination.variants, children) |variant, *child| {
                const payload = self.graph.variants.items[variants.start + variant.index].payload_type orelse {
                    child.* = variant;
                    continue;
                };
                const value = try self.allocator.create(facts.ValueEffect);
                value.* = try self.overlayReturnedReferenceRelations(function_id, variant.value.*, try self.projectValueEffect(origin, .{ .variant = variant.index }), payload);
                child.* = .{ .index = variant.index, .value = value };
            }
            result.variants = children;
        }
        return result;
    }

    fn overlay_capability_outputs(self: *Infer, destination: facts.ValueEffect, origin: facts.ValueEffect, ty: graph_mod.GlobalTypeId) anyerror!facts.ValueEffect {
        var result = destination;
        const semantic = self.graph.semanticType(ty);
        if (semantic == .builtin) {
            const storage = try self.scalar_storage_effect(origin);
            // Expanding a receipt's representation can create paths to its
            // scalar fields. Plain scalar contents do not carry the receipt.
            if (semantic.builtin != .Any and semantic.builtin != .Type and !types.hasDestructor(self.graph, ty))
                result.input_execution_receipts = &.{};
            result.input_storage_capabilities = storage.input_storage_capabilities;
            result.storage_capability_incomplete = storage.storage_capability_incomplete;
            result.input_storage_authorizations = storage.input_storage_authorizations;
            result.fresh_storage_capabilities = storage.fresh_storage_capabilities;
            result.unavailable_fresh_storage = storage.unavailable_fresh_storage;
            const validity = try self.allocator.dupe(facts.InputDependency, result.input_dependencies);
            for (validity) |*dependency| {
                dependency.validity_only = true;
                dependency.transfers_ownership = false;
            }
            result.input_dependencies = validity;
            return result;
        }
        if (types.arrayElement(self.graph, ty)) |element| {
            // Overlay represented elements only; array length is not an excuse
            // to expand a sparse summary into every physical slot.
            const fields = try self.allocator.alloc(facts.OutputFieldEffect, result.fields.len);
            for (result.fields, fields) |field, *output| {
                const value = try self.allocator.create(facts.ValueEffect);
                value.* = try self.overlay_capability_outputs(
                    field.value.*,
                    try self.projectValueEffect(origin, .{ .static_index = field.index }),
                    element,
                );
                output.* = .{ .index = field.index, .value = value };
            }
            result.fields = fields;
        }
        if (types.fields(self.graph, ty)) |range| {
            if (destination.fields_are_updates) {
                // Untouched fields come from the base snapshot at instantiation.
                // An inherited projection cannot describe a replacement slot.
                const fields = try self.allocator.dupe(facts.OutputFieldEffect, destination.fields);
                for (fields) |*field| {
                    const observed = for (origin.fields) |candidate| {
                        if (candidate.index == field.index) break candidate.value;
                    } else continue;
                    const field_ty = self.graph.fields.items[range.start + field.index].ty;
                    const value = try self.allocator.create(facts.ValueEffect);
                    value.* = try self.overlay_capability_outputs(field.value.*, observed.*, field_ty);
                    field.value = value;
                }
                result.fields = fields;
                return result;
            }
            const fields = try self.allocator.alloc(facts.OutputFieldEffect, range.len);
            for (self.graph.fields.items[range.start..][0..range.len], 0..) |field, index| {
                const value = try self.allocator.create(facts.ValueEffect);
                const projection = facts.Projection{ .field = @intCast(index) };
                value.* = try self.overlay_capability_outputs(try self.projectValueEffect(destination, projection), try self.projectValueEffect(origin, projection), field.ty);
                fields[index] = .{ .index = @intCast(index), .value = value };
            }
            result.fields = fields;
        }
        if (types.variants(self.graph, ty)) |range| if (destination.variants.len != 0) {
            const variants = try self.allocator.alloc(facts.OutputVariantEffect, destination.variants.len);
            for (destination.variants, 0..) |variant, index| {
                const payload_ty = self.graph.variants.items[range.start + variant.index].payload_type orelse {
                    variants[index] = variant;
                    continue;
                };
                const value = try self.allocator.create(facts.ValueEffect);
                value.* = try self.overlay_capability_outputs(variant.value.*, try self.projectValueEffect(origin, .{ .variant = variant.index }), payload_ty);
                variants[index] = .{ .index = variant.index, .value = value };
            }
            result.variants = variants;
        };
        return result;
    }

    fn merge_unavailable_fresh_storage(self: *Infer, left: []const facts.FreshStorageCapabilityState, right: []const facts.FreshStorageCapabilityState) ![]const facts.FreshStorageCapabilityState {
        var result = std.array_list.Managed(facts.FreshStorageCapabilityState).init(self.allocator);
        try result.appendSlice(left);
        for (right) |entry| {
            var found = false;
            for (result.items) |*previous| if (previous.source == entry.source) {
                previous.maybe_consumed = previous.maybe_consumed or entry.maybe_consumed;
                found = true;
                break;
            };
            if (!found) try result.append(entry);
        }
        return result.toOwnedSlice();
    }

    fn rebaseFreshSlice(self: *Infer, sources: []const facts.FreshEffectSource, call_node: graph_mod.GlobalNodeId) ![]const facts.FreshEffectSource {
        const result = try self.allocator.alloc(facts.FreshEffectSource, sources.len);
        const call_raw: u32 = @intFromEnum(call_node);
        for (sources, 0..) |source, index| {
            var hash = std.hash.Wyhash.init(0);
            hash.update(std.mem.asBytes(&call_raw));
            hash.update(std.mem.asBytes(&source));
            result[index] = @intCast(hash.final());
        }
        return result;
    }

    fn withOpaqueGenerationDependencies(self: *Infer, paths: []const facts.InputPath, effect: facts.ValueEffect) !facts.ValueEffect {
        var result = effect;
        var dependencies = std.array_list.Managed(facts.InputPath).init(self.allocator);
        try dependencies.appendSlice(effect.opaque_generation_dependencies);
        for (paths) |path| try appendInputPath(&dependencies, path);
        result.opaque_generation_dependencies = try dependencies.toOwnedSlice();
        return result;
    }

    fn opaqueGenerationSourcePaths(self: *Infer, effect: facts.ValueEffect) ![]const facts.InputPath {
        if (effect.input_places.len != 0) return effect.input_places;
        var paths = std.array_list.Managed(facts.InputPath).init(self.allocator);
        for (effect.input_dependencies) |dependency| try appendInputPath(&paths, dependency.path);
        // Loading a reference from a field/choice payload borrows the value
        // at that input Place. Its dependencies must remain required when a
        // caller consumes the reference inside a scalar-returning wrapper.
        for (effect.input_place_values) |path| try appendInputPath(&paths, path);
        return paths.toOwnedSlice();
    }

    fn inputIndex(self: *Infer, function_id: graph_mod.GlobalFunctionId, binding: graph_mod.GlobalBindingId) ?u32 {
        const function = self.graph.function(function_id);
        for (self.graph.binding_refs.items[function.input_bindings.start..][0..function.input_bindings.len], 0..) |candidate, index|
            if (candidate == binding) return @intCast(index);
        return null;
    }

    fn outputIndex(self: *Infer, function_id: graph_mod.GlobalFunctionId, binding: graph_mod.GlobalBindingId) ?usize {
        const function = self.graph.function(function_id);
        for (self.graph.binding_refs.items[function.output_bindings.start..][0..function.output_bindings.len], 0..) |candidate, index|
            if (candidate == binding) return index;
        return null;
    }

    fn variantIndex(self: *Infer, ty: graph_mod.GlobalTypeId, variant: graph_mod.GlobalVariantId) ?u32 {
        const range = types.variants(self.graph, ty) orelse return null;
        const raw = @intFromEnum(variant);
        if (raw < range.start or raw >= range.start + range.len) return null;
        return raw - range.start;
    }

    fn staticIndex(self: *Infer, node_id: graph_mod.GlobalNodeId) ?u32 {
        return switch (self.graph.node(node_id).content) {
            .int_literal => |value| if (value >= 0 and value <= std.math.maxInt(u32)) @intCast(value) else null,
            else => null,
        };
    }

    fn typeContainsPointer(self: *Infer, ty: graph_mod.GlobalTypeId) bool {
        return switch (self.graph.resolvedSemanticType(ty) orelse return false) {
            .pointer, .virtual => true,
            .array => |array| self.typeContainsPointer(array.element),
            .nullable => |child| self.typeContainsPointer(child),
            .inferred_errable => |value| self.typeContainsPointer(value.child),
            .structural, .nominal, .generic, .structural_choice, .inferred_choice => blk: {
                if (types.arrayElement(self.graph, ty)) |element| break :blk self.typeContainsPointer(element);
                if (types.fields(self.graph, ty)) |range| {
                    for (self.graph.fields.items[range.start..][0..range.len]) |field|
                        if (self.typeContainsPointer(field.ty)) break :blk true;
                }
                if (types.variants(self.graph, ty)) |range| {
                    for (self.graph.variants.items[range.start..][0..range.len]) |variant|
                        if (variant.payload_type) |payload| if (self.typeContainsPointer(payload)) break :blk true;
                }
                break :blk false;
            },
            .builtin, .definition => false,
        };
    }

    fn freshSource(self: *Infer, node: graph_mod.GlobalNodeId, role: u32) facts.FreshEffectSource {
        _ = self;
        const node_raw: u32 = @intFromEnum(node);
        var hash = std.hash.Wyhash.init(0);
        hash.update(std.mem.asBytes(&node_raw));
        hash.update(std.mem.asBytes(&role));
        return @intCast(hash.final());
    }
};

fn containsInputDependency(haystack: []const facts.InputDependency, needle: facts.InputDependency) bool {
    for (haystack) |candidate| {
        if (candidate.path.input_index != needle.path.input_index or
            candidate.path.storage_domain != needle.path.storage_domain or
            candidate.transfers_ownership != needle.transfers_ownership or
            candidate.validity_only != needle.validity_only or
            candidate.path.projections.len != needle.path.projections.len) continue;
        var equal = true;
        for (candidate.path.projections, needle.path.projections) |left, right| if (!std.meta.eql(left, right)) {
            equal = false;
            break;
        };
        if (equal) return true;
    }
    return false;
}

fn outputEffectHasFreshRole(effect: facts.ValueEffect) bool {
    if (effect.fresh_dependencies.len != 0 or effect.fresh_owned_roots.len != 0 or
        effect.fresh_storage_capabilities.len != 0) return true;
    for (effect.fields) |field| if (outputEffectHasFreshRole(field.value.*)) return true;
    for (effect.variants) |variant| if (outputEffectHasFreshRole(variant.value.*)) return true;
    return false;
}

fn outputEffectTransfersOwnership(effect: facts.ValueEffect) bool {
    for (effect.input_dependencies) |dependency| if (dependency.transfers_ownership) return true;
    for (effect.fields) |field| if (outputEffectTransfersOwnership(field.value.*)) return true;
    for (effect.variants) |variant| if (outputEffectTransfersOwnership(variant.value.*)) return true;
    return false;
}

fn pointerUseOperand(content: graph_mod.Node.Content) ?graph_mod.GlobalNodeId {
    return switch (content) {
        .dereference => |value| value.pointer,
        .array_index => |value| value.array_ptr,
        .array_store => |value| value.array_ptr,
        .struct_field_store => |value| value.struct_ptr,
        else => null,
    };
}

fn appendCapturedStorage(list: *std.array_list.Managed(facts.CapturedStorage), capture: facts.CapturedStorage) !void {
    for (list.items) |existing|
        if (existing.phase == capture.phase and existing.path.eql(capture.path)) return;
    try list.append(capture);
}

fn appendInputPath(list: *std.array_list.Managed(facts.InputPath), path: facts.InputPath) !void {
    for (list.items) |existing| if (existing.eql(path)) return;
    try list.append(path);
}

fn appendInputDependency(list: *std.array_list.Managed(facts.InputDependency), dependency: facts.InputDependency) !void {
    for (list.items) |existing| {
        if (existing.transfers_ownership != dependency.transfers_ownership or
            existing.validity_only != dependency.validity_only) continue;
        var paths = std.array_list.Managed(facts.InputPath).init(list.allocator);
        defer paths.deinit();
        try paths.append(existing.path);
        const before = paths.items.len;
        try appendInputPath(&paths, dependency.path);
        if (paths.items.len == before) return;
    }
    try list.append(dependency);
}

fn appendFresh(list: *std.array_list.Managed(facts.FreshEffectSource), source: facts.FreshEffectSource) !void {
    for (list.items) |existing| if (existing == source) return;
    try list.append(source);
}

test "output summaries reach a fixed point through reverse call dependencies" {
    const allocator = std.testing.allocator;
    var graph: graph_mod.GlobalSemanticGraph = .{};
    defer graph.deinit(allocator);

    const int_ty: graph_mod.GlobalTypeId = @enumFromInt(0);
    const pointer_ty: graph_mod.GlobalTypeId = @enumFromInt(1);
    try graph.types.append(allocator, .{ .builtin = .Int32 });
    try graph.types.append(allocator, .{ .pointer = .{ .child = int_ty, .mutability = .read_only } });
    const empty_name = try graph.addString(allocator, "");
    const source: primitives.SourceRef = .{ .file_index = 0, .offset = 0 };

    // wrapper(input0) -> output1 = identity(input0)
    // identity(input2) -> output3 = input2
    for (0..4) |_| try graph.bindings.append(allocator, .{
        .name = empty_name,
        .source = source,
        .ty = pointer_ty,
        .mutability = .variable,
    });
    try graph.binding_refs.appendSlice(allocator, &.{
        @as(graph_mod.GlobalBindingId, @enumFromInt(0)),
        @as(graph_mod.GlobalBindingId, @enumFromInt(1)),
        @as(graph_mod.GlobalBindingId, @enumFromInt(2)),
        @as(graph_mod.GlobalBindingId, @enumFromInt(3)),
    });

    const n0: graph_mod.GlobalNodeId = @enumFromInt(0);
    const n1: graph_mod.GlobalNodeId = @enumFromInt(1);
    const n2: graph_mod.GlobalNodeId = @enumFromInt(2);
    const n3: graph_mod.GlobalNodeId = @enumFromInt(3);
    const n4: graph_mod.GlobalNodeId = @enumFromInt(4);
    const n5: graph_mod.GlobalNodeId = @enumFromInt(5);
    try graph.nodes.append(allocator, .{ .source = source, .ty = pointer_ty, .content = .{ .binding_use = @enumFromInt(0) } });
    try graph.value_fields.append(allocator, .{ .name = empty_name, .value = n0 });
    try graph.nodes.append(allocator, .{ .source = source, .ty = null, .content = .{ .struct_value_literal = .{ .fields = .{ .start = 0, .len = 1 } } } });
    try graph.nodes.append(allocator, .{ .source = source, .ty = pointer_ty, .content = .{ .function_call = .{ .callee = @enumFromInt(1), .input = n1 } } });
    try graph.nodes.append(allocator, .{ .source = source, .ty = null, .content = .{ .assignment = .{ .binding = @enumFromInt(1), .value = n2 } } });
    try graph.nodes.append(allocator, .{ .source = source, .ty = pointer_ty, .content = .{ .binding_use = @enumFromInt(2) } });
    try graph.nodes.append(allocator, .{ .source = source, .ty = null, .content = .{ .assignment = .{ .binding = @enumFromInt(3), .value = n4 } } });
    const n6: graph_mod.GlobalNodeId = @enumFromInt(6);
    try graph.nodes.append(allocator, .{ .source = source, .ty = int_ty, .content = .{ .dereference = .{ .pointer = n4, .ty = int_ty, .pointer_type = pointer_ty } } });
    try graph.node_refs.appendSlice(allocator, &.{ n3, n6, n5 });
    try graph.blocks.append(allocator, .{ .nodes = .{ .start = 0, .len = 1 } });
    try graph.blocks.append(allocator, .{ .nodes = .{ .start = 1, .len = 2 } });

    // Declaration identity is irrelevant to summary inference; valid slots keep
    // graph invariants intact for other consumers.
    for (0..2) |_| try graph.declarations.append(allocator, .{
        .kind = .function,
        .name = empty_name,
        .source = source,
    });
    try graph.functions.append(allocator, .{
        .declaration = @enumFromInt(0),
        .input = .{ .start = 0, .len = 0 },
        .output = .{ .start = 0, .len = 0 },
        .body = @enumFromInt(0),
        .input_bindings = .{ .start = 0, .len = 1 },
        .output_bindings = .{ .start = 1, .len = 1 },
    });
    try graph.functions.append(allocator, .{
        .declaration = @enumFromInt(1),
        .input = .{ .start = 0, .len = 0 },
        .output = .{ .start = 0, .len = 0 },
        .body = @enumFromInt(1),
        .input_bindings = .{ .start = 2, .len = 1 },
        .output_bindings = .{ .start = 3, .len = 1 },
    });

    // An unrelated extern population must not add inference work or prevent
    // convergence of callers whose summaries do carry effects.
    for (0..128) |_| {
        const declaration: graph_mod.GlobalDeclId = @enumFromInt(@as(u32, @intCast(graph.declarations.items.len)));
        try graph.declarations.append(allocator, .{ .kind = .function, .name = empty_name, .source = source });
        try graph.functions.append(allocator, .{
            .declaration = declaration,
            .input = .{ .start = 0, .len = 0 },
            .output = .{ .start = 0, .len = 0 },
            .body = null,
            .input_bindings = .{ .start = 0, .len = 0 },
            .output_bindings = .{ .start = 0, .len = 0 },
        });
    }

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const summary_allocator = arena.allocator();
    var engine = summaries.Engine.init(summary_allocator);
    defer engine.deinit();
    var infer = Infer.init(summary_allocator, &graph, &engine);
    infer.scratch_allocator = allocator;
    defer infer.deinit();
    try infer.inferSafetySummariesFixedPoint();
    try std.testing.expect(infer.evaluations < graph.functions.items.len);

    const wrapper = engine.summaries.get(@enumFromInt(0)).?;
    const identity = engine.summaries.get(@enumFromInt(1)).?;
    try std.testing.expectEqual(@as(usize, 1), identity.outputs.len);
    try std.testing.expectEqual(@as(usize, 1), identity.outputs[0].input_dependencies.len);
    try std.testing.expectEqual(@as(u32, 0), identity.outputs[0].input_dependencies[0].path.input_index);
    try std.testing.expectEqual(@as(usize, 1), wrapper.outputs[0].input_dependencies.len);
    try std.testing.expectEqual(@as(u32, 0), wrapper.outputs[0].input_dependencies[0].path.input_index);

    try std.testing.expectEqual(@as(usize, 1), identity.required_live_inputs.len);
    try std.testing.expectEqual(@as(u32, 0), identity.required_live_inputs[0].input_index);
    try std.testing.expectEqual(@as(usize, 1), wrapper.required_live_inputs.len);
    try std.testing.expectEqual(@as(u32, 0), wrapper.required_live_inputs[0].input_index);
    try expectGlobalReseedingStable(&infer);
    // Stable evaluations release their temporary facts and reuse the published
    // approximation rather than growing the summary arena on every attempt.
    const retained_capacity = arena.queryCapacity();
    for (0..16) |_| {
        const repeated = try infer.inferPublishedFunction(@enumFromInt(0));
        try std.testing.expect(repeated.outputs.ptr == wrapper.outputs.ptr);
    }
    try std.testing.expectEqual(retained_capacity, arena.queryCapacity());

    // The same forwarding body must publish exactly the guarantee supplied
    // by its callee, including a checked range outside the source view.
    {
        var graded = summaries.Engine.init(summary_allocator);
        defer graded.deinit();
        _ = try graded.updateSummary(@enumFromInt(0), .{ .outputs = &.{.{}} });
        var forwarding = Infer.init(summary_allocator, &graph, &graded);
        defer forwarding.deinit();
        try graph.fields.append(allocator, .{ .name = empty_name, .source = source, .ty = pointer_ty });
        graph.functions.items[0].output.len = 1;
        defer graph.functions.items[0].output.len = 0;
        graph.bindings.items[0].mutability = .constant;
        defer graph.bindings.items[0].mutability = .variable;
        for (std.enums.values(facts.ReferenceRelation.Grade)) |grade| {
            const published: facts.ReferenceRelation = .{ .source = .{ .input_index = 0 }, .grade = grade };
            _ = try graded.updateSummary(@enumFromInt(1), .{ .outputs = &.{.{ .reference_relation = published }} });
            const result = try forwarding.inferFunction(@enumFromInt(0));
            try std.testing.expectEqual(grade, result.outputs[0].reference_relation.?.grade);
        }
    }

    // Add a back edge while preserving identity's local source of effects.
    // Reversing the function IDs then exercises both initial scheduling orders.
    const back_input: graph_mod.GlobalNodeId = @enumFromInt(7);
    const back_call: graph_mod.GlobalNodeId = @enumFromInt(8);
    try graph.value_fields.append(allocator, .{ .name = empty_name, .value = n4 });
    try graph.nodes.append(allocator, .{ .source = source, .ty = null, .content = .{ .struct_value_literal = .{ .fields = .{ .start = 1, .len = 1 } } } });
    try graph.nodes.append(allocator, .{ .source = source, .ty = pointer_ty, .content = .{ .function_call = .{ .callee = @enumFromInt(0), .input = back_input } } });
    try graph.node_refs.append(allocator, back_call);
    graph.blocks.items[1].nodes.len = 3;
    for (0..2) |order| {
        if (order == 1) {
            std.mem.swap(graph_mod.Function, &graph.functions.items[0], &graph.functions.items[1]);
            graph.nodes.items[@intFromEnum(n2)].content.function_call.callee = @enumFromInt(0);
            graph.nodes.items[@intFromEnum(back_call)].content.function_call.callee = @enumFromInt(1);
        }
        var recursive_engine = summaries.Engine.init(summary_allocator);
        defer recursive_engine.deinit();
        var recursive_infer = Infer.init(summary_allocator, &graph, &recursive_engine);
        recursive_infer.scratch_allocator = allocator;
        defer recursive_infer.deinit();
        try recursive_infer.inferSafetySummariesFixedPoint();
        for (0..2) |raw| {
            const summary = recursive_engine.summaries.get(@enumFromInt(raw)).?;
            try std.testing.expect(summaries.summaryEql(identity, summary));
        }
        try expectGlobalReseedingStable(&recursive_infer);
    }
}

/// A complete global sweep must observe the same summaries after dependency
/// convergence. This compares all dimensions through the engine's equality,
/// independently of whether a missing dependency would schedule an observer.
fn expectGlobalReseedingStable(infer: *Infer) !void {
    for (infer.graph.functions.items, 0..) |_, raw| {
        const function: graph_mod.GlobalFunctionId = @enumFromInt(raw);
        infer.virtual_summaries.clearRetainingCapacity();
        infer.engine.beginInference(function);
        const next = try infer.inferFunction(function);
        try infer.engine.endInference();
        try std.testing.expect(summaries.summaryEql(infer.engine.summaries.get(function).?, next));
    }
}

test "result substitution observes new binding facts and symbolic overrides" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var graph: graph_mod.GlobalSemanticGraph = .{};
    defer graph.deinit(allocator);
    const source = primitives.SourceRef{ .file_index = 0, .offset = 0 };
    const name = try graph.addString(allocator, "value");
    try graph.types.append(allocator, .{ .builtin = .Int32 });
    try graph.declarations.append(allocator, .{ .kind = .function, .name = name, .source = source });
    try graph.functions.append(allocator, .{ .declaration = @enumFromInt(0), .input = .{ .start = 0, .len = 0 }, .output = .{ .start = 0, .len = 0 } });
    try graph.bindings.append(allocator, .{ .name = name, .source = source, .ty = @enumFromInt(0), .mutability = .variable });
    try graph.nodes.append(allocator, .{ .source = source, .ty = @enumFromInt(0), .content = .{ .binding_use = @enumFromInt(0) } });
    var engine = summaries.Engine.init(allocator);
    defer engine.deinit();
    var inference = Infer.init(allocator, &graph, &engine);
    defer inference.deinit();
    const argument = graph_mod.ValueField{ .name = name, .value = @enumFromInt(0) };
    const dependency: facts.ValueEffect = .{ .input_dependencies = &.{.{ .path = .{ .input_index = 0 } }} };
    const result: facts.ValueEffect = .{ .fields = &.{
        .{ .index = 0, .value = &dependency },
        .{ .index = 1, .value = &dependency },
    } };
    try inference.bindings.put(@enumFromInt(0), &.{ .fresh_storage_capabilities = &.{7} });
    const first = try inference.substituteOutput(@enumFromInt(0), result, &.{argument});
    for (first.fields) |field| try std.testing.expectEqual(@as(usize, 7), field.value.fresh_storage_capabilities[0]);
    const constant_payload: facts.ValueEffect = .{ .fresh_owned_roots = &.{23} };
    const constant: facts.ValueEffect = .{ .variants = &.{.{ .index = 0, .value = &constant_payload }} };
    const shared_constant = try inference.substituteOutput(@enumFromInt(0), constant, &.{argument});
    try std.testing.expect(summaries.valueEffectEql(constant, shared_constant));
    try std.testing.expect(constant.variants.ptr == shared_constant.variants.ptr);

    try inference.bindings.put(@enumFromInt(0), &.{ .fresh_storage_capabilities = &.{13} });
    const second = try inference.substituteOutput(@enumFromInt(0), result, &.{argument});
    for (second.fields) |field| try std.testing.expectEqual(@as(usize, 13), field.value.fresh_storage_capabilities[0]);
    // Exercise the dynamic buffer as well as the small ordinary-call buffer.
    const wider = try inference.substituteOutput(@enumFromInt(0), result, &.{ argument, argument, argument, argument, argument });
    try std.testing.expect(summaries.valueEffectEql(second, wider));
    const overridden = try inference.substituteOutputWithOverride(@enumFromInt(0), result, &.{argument}, .{ .input_index = 0, .effect = .{ .fresh_storage_capabilities = &.{19} } });
    for (overridden.fields) |field| try std.testing.expectEqual(@as(usize, 0), field.value.fresh_storage_capabilities.len);
    for (first.fields) |field| try std.testing.expectEqual(@as(usize, 7), field.value.fresh_storage_capabilities[0]);
}

test "erased anchor validity is not an observation of the stored value representation" {
    const a = std.testing.allocator;
    var graph: graph_mod.GlobalSemanticGraph = .{};
    defer graph.deinit(a);
    try graph.types.appendSlice(a, &.{ .{ .builtin = .Any }, .{ .pointer = .{ .child = @enumFromInt(0), .mutability = .read_only } } });
    try graph.fields.append(a, .{ .name = .{ .start = 0, .len = 0 }, .source = .{ .file_index = 0, .offset = 0 }, .ty = @enumFromInt(1) });
    try graph.functions.append(a, .{ .declaration = @enumFromInt(0), .input = .{ .start = 0, .len = 1 }, .output = .{ .start = 0, .len = 0 } });
    var engine = summaries.Engine.init(a);
    defer engine.deinit();
    var infer = Infer.init(a, &graph, &engine);
    defer infer.deinit();
    var observations = std.array_list.Managed(facts.InputPath).init(a);
    defer observations.deinit();
    infer.observation_sink = &observations;
    try infer.recordInputStorageObservation(@enumFromInt(0), .{ .input_index = 0 }, &.{});
    try std.testing.expectEqual(@as(usize, 0), observations.items.len);
}

test "storage observation conflicts preserve order and ended generations after reinitialization" {
    const a = std.testing.allocator;
    var engine = summaries.Engine.init(a);
    defer engine.deinit();
    var infer = Infer.init(a, undefined, &engine);
    defer infer.deinit();
    var observations = std.array_list.Managed(facts.InputPath).init(a);
    defer observations.deinit();
    var conflicts = std.array_list.Managed(facts.StorageObservationConflict).init(a);
    defer conflicts.deinit();
    infer.observation_sink = &observations;
    infer.observation_conflict_sink = &conflicts;
    const consumed = facts.InputPath{ .input_index = 0, .projections = &.{.{ .field = 0 }} };
    const observed = facts.InputPath{ .input_index = 1, .projections = &.{.{ .field = 1 }} };
    try infer.recordStorageObservation(observed, &.{});
    try std.testing.expectEqual(@as(usize, 0), conflicts.items.len);
    var post = facts.PlacePostState{ .target = consumed, .initializedness = .deinitialized, .ends_previous_roots = true };
    try infer.recordStorageObservation(observed, &.{post});
    try std.testing.expectEqual(@as(usize, 1), conflicts.items.len);
    try std.testing.expect(infer.inputPathEqual(consumed, conflicts.items[0].incompatible));
    try std.testing.expect(infer.inputPathEqual(observed, conflicts.items[0].observed));
    post.initializedness = .initialized;
    post.initialization = .definite;
    try infer.recordStorageObservation(observed, &.{post});
    try std.testing.expectEqual(@as(usize, 1), conflicts.items.len);
    try std.testing.expectEqual(@as(usize, 1), observations.items.len);
    const first_leaf = facts.InputPath{ .input_index = 0, .projections = &.{ .{ .field = 0 }, .dereference, .{ .field = 0 } } };
    const second_leaf = facts.InputPath{ .input_index = 0, .projections = &.{ .{ .field = 1 }, .dereference } };
    post.target = first_leaf;
    try infer.recordStorageObservation(second_leaf, &.{post});
    try std.testing.expectEqual(@as(usize, 2), conflicts.items.len);
    // A renewed access within the first referent is handled by its concrete
    // generation; it does not impose disjointness from its own field.
    try infer.recordStorageObservation(.{ .input_index = 0, .projections = &.{ .{ .field = 0 }, .dereference, .{ .field = 1 } } }, &.{post});
    try std.testing.expectEqual(@as(usize, 2), conflicts.items.len);
}

test "projected summary writes retain only intrinsic explicit anchors on the parent" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var graph: graph_mod.GlobalSemanticGraph = .{};
    defer graph.deinit(a);
    var engine = summaries.Engine.init(a);
    defer engine.deinit();
    var infer = Infer.init(a, &graph, &engine);
    defer infer.deinit();
    const child: facts.ValueEffect = .{ .explicit_dependency = true, .fresh_dependencies = &.{7} };
    const parent: facts.ValueEffect = .{};
    const updated = try infer.storeEffectProjection(parent, &.{.{ .field = 0 }}, child);
    try std.testing.expect(!updated.explicit_dependency);
    try std.testing.expect(updated.fields[0].value.explicit_dependency);
    const anchored = try infer.storeEffectProjection(.{ .explicit_dependency = true }, &.{.{ .field = 0 }}, child);
    try std.testing.expect(anchored.explicit_dependency);
}

test "nested replacement preserves projected input evidence for siblings" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var graph: graph_mod.GlobalSemanticGraph = .{};
    defer graph.deinit(a);
    var engine = summaries.Engine.init(a);
    defer engine.deinit();
    var infer = Infer.init(a, &graph, &engine);
    defer infer.deinit();
    var before = try infer.withOwnershipTransfer(try infer.inputValueEffect(0, &.{}));
    before.virtual_receiver_input = .{ .input_index = 0 };
    const updated = try infer.storeEffectProjection(before, &.{ .{ .field = 1 }, .{ .field = 2 } }, .{});
    try std.testing.expect(updated.fields_are_updates);
    const untouched = try infer.projectValueEffect(updated, .{ .field = 0 });
    try std.testing.expectEqual(@as(usize, 1), untouched.input_dependencies.len);
    try std.testing.expect(untouched.input_dependencies[0].path.eql(.{ .input_index = 0, .projections = &.{.{ .field = 0 }} }));
    const nested = try infer.projectValueEffect(updated, .{ .field = 1 });
    try std.testing.expect(nested.fields_are_updates);
    const sibling = try infer.projectValueEffect(nested, .{ .field = 3 });
    try std.testing.expectEqual(@as(usize, 1), sibling.input_dependencies.len);
    try std.testing.expect(sibling.input_dependencies[0].path.eql(.{
        .input_index = 0,
        .projections = &.{ .{ .field = 1 }, .{ .field = 3 } },
    }));
    const replaced = try infer.projectValueEffect(nested, .{ .field = 2 });
    try std.testing.expect(facts.isEmptyValue(replaced));

    // An enclosing caller can add its own replacement without flattening
    // either change or losing the original source of untouched fields.
    var caller = try infer.withOwnershipTransfer(try infer.inputValueEffect(4, &.{}));
    caller.virtual_receiver_input = .{ .input_index = 4 };
    caller = try infer.storeEffectProjection(caller, &.{.{ .field = 3 }}, .{ .concurrent_receiver = true });
    const arguments: []const graph_mod.ValueField = &.{.{ .name = .{ .start = 0, .len = 0 }, .value = @enumFromInt(0) }};
    var entries = [_]Infer.ArgumentFacts{.{ .effect = caller, .paths = &.{}, .pointee_ready = true }};
    var context: Infer.SubstitutionContext = .{ .infer = &infer, .function = @enumFromInt(0), .arguments = arguments, .entries = &entries };
    const composed = try infer.substituteOutputInContext(updated, null, &context);
    try std.testing.expect(composed.fields_are_updates);
    try std.testing.expect((try infer.projectValueEffect(composed, .{ .field = 3 })).concurrent_receiver);
    const inherited = try infer.projectValueEffect(composed, .{ .field = 0 });
    try std.testing.expectEqual(@as(usize, 1), inherited.input_dependencies.len);
    try std.testing.expect(inherited.input_dependencies[0].path.eql(.{ .input_index = 4, .projections = &.{.{ .field = 0 }} }));
}

test "projected replacement does not regain the previous slot's capability" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var graph: graph_mod.GlobalSemanticGraph = .{};
    defer graph.deinit(a);
    try graph.types.appendSlice(a, &.{ .{ .builtin = .Int32 }, .{ .structural = .{ .fields = .{ .start = 0, .len = 2 } } } });
    const field: graph_mod.Field = .{ .name = .{ .start = 0, .len = 0 }, .source = .{ .file_index = 0, .offset = 0 }, .ty = @enumFromInt(0) };
    try graph.fields.appendSlice(a, &.{ field, field });
    var engine = summaries.Engine.init(a);
    defer engine.deinit();
    var infer = Infer.init(a, &graph, &engine);
    defer infer.deinit();

    const entry = try infer.inputValueEffect(0, &.{});
    var moved = try infer.withOwnershipTransfer(entry);
    moved.virtual_receiver_input = .{ .input_index = 0 };
    const updated = try infer.storeEffectProjection(moved, &.{.{ .field = 0 }}, .{});
    const partial_origin = try infer.storeEffectProjection(moved, &.{.{ .field = 1 }}, .{});
    const overlaid = try infer.overlay_capability_outputs(updated, partial_origin, @enumFromInt(1));
    try std.testing.expectEqual(@as(usize, 1), overlaid.fields.len);
    try std.testing.expect(facts.isEmptyValue(try infer.projectValueEffect(overlaid, .{ .field = 0 })));
    const untouched = try infer.projectValueEffect(overlaid, .{ .field = 1 });
    try std.testing.expectEqual(@as(usize, 1), untouched.input_dependencies.len);
}

test "conditional projected replacements join with the original field" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var graph: graph_mod.GlobalSemanticGraph = .{};
    defer graph.deinit(a);
    var engine = summaries.Engine.init(a);
    defer engine.deinit();
    var infer = Infer.init(a, &graph, &engine);
    defer infer.deinit();

    var original = try infer.withOwnershipTransfer(try infer.inputValueEffect(0, &.{}));
    original.virtual_receiver_input = .{ .input_index = 0 };
    const replaced = try infer.storeEffectProjection(original, &.{.{ .field = 0 }}, .{ .concurrent_receiver = true });
    for ([_]facts.ValueEffect{
        try infer.joinStorageAlternatives(null, original, replaced),
        try infer.joinStorageAlternatives(null, replaced, original),
    }) |joined| {
        try std.testing.expect(joined.fields_are_updates);
        const changed = try infer.projectValueEffect(joined, .{ .field = 0 });
        try std.testing.expect(!changed.concurrent_receiver);
        try std.testing.expectEqual(@as(usize, 1), changed.input_dependencies.len);
        try std.testing.expect(changed.input_dependencies[0].path.eql(.{ .input_index = 0, .projections = &.{.{ .field = 0 }} }));
        const untouched = try infer.projectValueEffect(joined, .{ .field = 1 });
        try std.testing.expectEqual(@as(usize, 1), untouched.input_dependencies.len);
        try std.testing.expect(untouched.input_dependencies[0].path.eql(.{ .input_index = 0, .projections = &.{.{ .field = 1 }} }));
    }
}

test "fresh storage availability preserves unchanged trees and marks nested consumption" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var graph: graph_mod.GlobalSemanticGraph = .{};
    defer graph.deinit(allocator);
    var engine = summaries.Engine.init(allocator);
    defer engine.deinit();
    var inference = Infer.init(allocator, &graph, &engine);
    defer inference.deinit();

    const payload: facts.ValueEffect = .{
        .fresh_storage_capabilities = &.{7},
        .unavailable_fresh_storage = &.{.{ .source = 11, .maybe_consumed = true }},
    };
    const original: facts.ValueEffect = .{ .fields = &.{.{ .index = 0, .value = &payload }} };
    const unchanged = try inference.mark_unavailable_fresh_storage(original, &.{.{
        .source = .{ .input = .{ .input_index = 0 } },
        .minimum = 1,
        .maximum = 1,
    }});
    try std.testing.expect(summaries.valueEffectEql(original, unchanged));
    try std.testing.expect(original.fields.ptr == unchanged.fields.ptr);
    const joined = try inference.mergeValueEffects(original, unchanged);
    try std.testing.expect(summaries.valueEffectEql(original, joined));
    try std.testing.expect(original.fields.ptr == joined.fields.ptr);

    const consumed = try inference.mark_unavailable_fresh_storage(original, &.{.{
        .source = .{ .fresh = 7 },
        .minimum = 0,
        .maximum = 1,
    }});
    try std.testing.expectEqual(@as(usize, 2), consumed.fields[0].value.unavailable_fresh_storage.len);
    try std.testing.expectEqual(@as(usize, 7), consumed.fields[0].value.unavailable_fresh_storage[1].source);
    try std.testing.expect(consumed.fields[0].value.unavailable_fresh_storage[1].maybe_consumed);
    try std.testing.expectEqual(@as(usize, 1), original.fields[0].value.unavailable_fresh_storage.len);
    const combined = try inference.mergeValueEffects(original, consumed);
    try std.testing.expect(summaries.valueEffectEql(consumed, combined));
    const rebased = try inference.rebaseFreshSources(original, @enumFromInt(1));
    const other_call = try inference.rebaseFreshSources(original, @enumFromInt(2));
    try std.testing.expect(!summaries.valueEffectEql(rebased, other_call));
    try std.testing.expectEqual(@as(usize, 7), original.fields[0].value.fresh_storage_capabilities[0]);

    const borrowed: facts.ValueEffect = .{ .input_dependencies = &.{.{ .path = .{ .input_index = 0 } }} };
    const borrowed_record: facts.ValueEffect = .{ .fields = &.{.{ .index = 0, .value = &borrowed }} };
    const shared = try inference.rebaseFreshSources(borrowed_record, @enumFromInt(3));
    try std.testing.expect(summaries.valueEffectEql(borrowed_record, shared));
    try std.testing.expect(borrowed_record.fields.ptr == shared.fields.ptr);
}

test "input post-state joins retain caller-visible transitions" {
    var graph: graph_mod.GlobalSemanticGraph = .{};
    defer graph.deinit(std.testing.allocator);
    var engine = summaries.Engine.init(std.testing.allocator);
    defer engine.deinit();
    var inference = Infer.init(std.testing.allocator, &graph, &engine);
    defer inference.deinit();

    var states = std.array_list.Managed(facts.PlacePostState).init(std.testing.allocator);
    defer states.deinit();
    const target = facts.InputPath{ .input_index = 0 };

    try inference.recordInputPostState(&states, &.{target}, .{ .initialized = true }, .{}, false, false, false, false, .preserved);
    try std.testing.expectEqual(@as(usize, 1), states.items.len);
    try std.testing.expectEqual(value_state.Initializedness.initialized, states.items[0].initializedness);
    try std.testing.expect(!states.items[0].refreshes_storage_generation);

    try inference.recordInputPostState(&states, &.{target}, .{ .deinitialized = true }, .{}, true, false, false, false, .preserved);
    try inference.recordInputPostState(&states, &.{target}, .{ .initialized = true }, .{}, false, false, false, false, .preserved);
    try std.testing.expect(states.items[0].refreshes_storage_generation);

    var changed = std.array_list.Managed(facts.PlacePostState).init(std.testing.allocator);
    defer changed.deinit();
    try changed.append(.{ .target = target, .initializedness = .moved });
    var unchanged = std.array_list.Managed(facts.PlacePostState).init(std.testing.allocator);
    defer unchanged.deinit();
    var joined = std.array_list.Managed(facts.PlacePostState).init(std.testing.allocator);
    defer joined.deinit();
    try inference.joinInputPostStates(&joined, &changed, &unchanged);
    try std.testing.expectEqual(value_state.Initializedness.maybe_initialized, joined.items[0].initializedness);

    try unchanged.append(.{ .target = target, .initializedness = .deinitialized });
    try inference.joinInputPostStates(&joined, &changed, &unchanged);
    const possibilities = joined.items[0].initializationFacts();
    try std.testing.expectEqual(value_state.Initialization{ .moved = true, .deinitialized = true }, possibilities);

    states.clearRetainingCapacity();
    try inference.recordInputPostState(&states, &.{target}, possibilities, .{}, false, false, false, false, .preserved);
    try std.testing.expectEqual(possibilities, states.items[0].initializationFacts());

    states.clearRetainingCapacity();
    try inference.recordInputPostState(&states, &.{target}, .{ .deinitialized = true }, .{}, true, false, false, false, .preserved);
    try inference.recordInputPostState(&states, &.{target}, .{ .initialized = true }, .{}, false, false, false, false, .possible);
    try std.testing.expectEqual(value_state.Initialization{ .initialized = true, .deinitialized = true }, states.items[0].initializationFacts());
}

test "scalar record post-state joins keep generation and contents separate" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var graph: graph_mod.GlobalSemanticGraph = .{};
    defer graph.deinit(a);
    const source: primitives.SourceRef = .{ .file_index = 0, .offset = 0 };
    const name: primitives.StringRange = .{ .start = 0, .len = 0 };
    try graph.types.appendSlice(a, &.{
        .{ .builtin = .UInt8 },
        .{ .structural = .{ .fields = .{ .start = 0, .len = 1 } } },
        .{ .pointer = .{ .child = @enumFromInt(1), .mutability = .read_write } },
    });
    try graph.fields.appendSlice(a, &.{
        .{ .name = name, .source = source, .ty = @enumFromInt(0) },
        .{ .name = name, .source = source, .ty = @enumFromInt(2) },
    });
    try graph.functions.append(a, .{ .declaration = @enumFromInt(0), .input = .{ .start = 1, .len = 1 }, .output = .{ .start = 0, .len = 0 } });
    var engine = summaries.Engine.init(a);
    defer engine.deinit();
    var infer = Infer.init(a, &graph, &engine);
    defer infer.deinit();
    infer.post_state_function = @enumFromInt(0);
    var written = std.array_list.Managed(facts.PlacePostState).init(a);
    const unchanged = std.array_list.Managed(facts.PlacePostState).init(a);
    var joined = std.array_list.Managed(facts.PlacePostState).init(a);
    const target: facts.InputPath = .{ .input_index = 0 };
    const replacement: facts.ValueEffect = .{ .fields = &.{.{ .index = 0, .value = &facts.empty_value_effect }} };
    try infer.recordInputPostState(&written, &.{target}, .{ .initialized = true }, replacement, false, true, false, false, .definite);
    try infer.joinInputPostStates(&joined, &written, &unchanged);
    const post = joined.items[0];
    try std.testing.expect(post.refreshes_storage_generation);
    try std.testing.expect(!post.value.reference_target_incomplete);
    const field = try infer.projectValueEffect(post.value, .{ .field = 0 });
    try std.testing.expectEqual(@as(usize, 1), field.input_place_values.len);
    try std.testing.expect(field.input_place_values[0].eql(.{ .input_index = 0, .projections = &.{.{ .field = 0 }} }));
}

test "initialization effects distinguish definite writes from preserved entry values" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var graph: graph_mod.GlobalSemanticGraph = .{};
    defer graph.deinit(allocator);
    var engine = summaries.Engine.init(allocator);
    defer engine.deinit();
    var inference = Infer.init(allocator, &graph, &engine);
    defer inference.deinit();
    var written = std.array_list.Managed(facts.PlacePostState).init(allocator);
    defer written.deinit();
    var untouched = std.array_list.Managed(facts.PlacePostState).init(allocator);
    defer untouched.deinit();
    var joined = std.array_list.Managed(facts.PlacePostState).init(allocator);
    defer joined.deinit();
    const target = facts.InputPath{ .input_index = 0 };
    try inference.recordInputPostState(&written, &.{target}, .{ .initialized = true }, .{}, false, false, false, false, .definite);
    try inference.joinInputPostStates(&joined, &written, &untouched);
    // Both exits assume an initialized input, but only one writes a new value.
    try std.testing.expectEqual(.initialized, joined.items[0].initializedness);
    try std.testing.expectEqual(.possible, joined.items[0].initialization);
    try inference.joinInputPostStates(&joined, &written, &written);
    try std.testing.expectEqual(.definite, joined.items[0].initialization);
    try inference.recordInputPostState(&written, &.{target}, .{ .deinitialized = true }, .{}, true, false, false, false, .preserved);
    try std.testing.expectEqual(.preserved, written.items[0].initialization);
    try inference.recordInputPostState(&written, &.{target}, .{ .initialized = true }, .{}, false, false, false, false, .definite);
    try std.testing.expectEqual(.definite, written.items[0].initialization);
    try std.testing.expect(written.items[0].refreshes_storage_generation);
    // Either branch writes the cell, but only one publishes its referent.
    try untouched.append(written.items[0]);
    written.items[0].value = .{ .input_places = &.{target} };
    try inference.joinInputPostStates(&joined, &written, &untouched);
    try std.testing.expect(joined.items[0].value.reference_target_incomplete);
}

test "repopulation under an ended ancestor does not survive a summary" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var graph: graph_mod.GlobalSemanticGraph = .{};
    defer graph.deinit(allocator);
    var engine = summaries.Engine.init(allocator);
    defer engine.deinit();
    var inference = Infer.init(allocator, &graph, &engine);
    defer inference.deinit();

    const child_projections = [_]facts.Projection{.{ .field = 0 }};
    const states = [_]facts.PlacePostState{
        .{
            .target = .{ .input_index = 0, .projections = &child_projections },
            .initializedness = .initialized,
            .may_repopulate_opaque_storage = true,
        },
        .{
            .target = .{ .input_index = 0 },
            .initializedness = .deinitialized,
        },
    };
    try std.testing.expect(!inference.summaryMayRepopulateOpaqueStorage(.{ .input_post_states = &states }));

    const unrelated = [_]facts.PlacePostState{
        states[0],
        .{
            .target = .{ .input_index = 1 },
            .initializedness = .deinitialized,
        },
    };
    try std.testing.expect(inference.summaryMayRepopulateOpaqueStorage(.{ .input_post_states = &unrelated }));
}
test "opaque ownership post-state joins preserve storage correlation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var graph: graph_mod.GlobalSemanticGraph = .{};
    defer graph.deinit(allocator);
    var engine = summaries.Engine.init(allocator);
    defer engine.deinit();
    var inference = Infer.init(allocator, &graph, &engine);
    defer inference.deinit();

    const target = facts.InputPath{ .input_index = 0 };
    const storage = facts.InputPath{ .input_index = 1 };
    const other_storage = facts.InputPath{ .input_index = 2 };
    var opaque_branch = std.array_list.Managed(facts.PlacePostState).init(allocator);
    defer opaque_branch.deinit();
    try inference.recordOpaqueOwnershipConsumption(&opaque_branch, &.{target}, .definite, storage);
    var plain = std.array_list.Managed(facts.PlacePostState).init(allocator);
    defer plain.deinit();
    var conditional = std.array_list.Managed(facts.PlacePostState).init(allocator);
    defer conditional.deinit();
    try inference.joinInputPostStates(&conditional, &opaque_branch, &plain);
    try std.testing.expectEqual(facts.OpaqueOwnershipConsumption.conditional, conditional.items[0].opaque_ownership);
    try std.testing.expect(inference.optionalInputPathEqual(storage, conditional.items[0].opaque_storage));

    var other = std.array_list.Managed(facts.PlacePostState).init(allocator);
    defer other.deinit();
    try inference.recordOpaqueOwnershipConsumption(&other, &.{target}, .definite, other_storage);
    var ambiguous = std.array_list.Managed(facts.PlacePostState).init(allocator);
    defer ambiguous.deinit();
    try inference.joinInputPostStates(&ambiguous, &opaque_branch, &other);
    try std.testing.expectEqual(facts.OpaqueOwnershipConsumption.ambiguous, ambiguous.items[0].opaque_ownership);
    try std.testing.expect(ambiguous.items[0].opaque_storage == null);
}

test "safety summaries have no false exit from literal true loop" {
    const a = std.testing.allocator;
    var graph: graph_mod.GlobalSemanticGraph = .{};
    defer graph.deinit(a);
    const source: @import("../primitives/schema.zig").SourceRef = .{ .file_index = 0, .offset = 0 };
    try graph.nodes.append(a, .{ .source = source, .ty = null, .content = .{ .bool_literal = true } });
    try graph.blocks.append(a, .{ .nodes = .{ .start = 0, .len = 0 } });
    var engine = summaries.Engine.init(a);
    defer engine.deinit();
    var infer = Infer.init(a, &graph, &engine);
    defer infer.deinit();
    var flow = Infer.CapabilityFlow.init(a);
    defer flow.deinit();
    var exits: ?Infer.CapabilityFlow = null;
    defer if (exits) |*exit| exit.deinit();
    const loop: @import("finite_dataflow.zig").SemanticLoop = .{
        .body = @enumFromInt(0),
        .control = .{ .condition = @enumFromInt(0) },
    };
    var post_flow = Infer.InputPostStateFlow.init(a);
    defer post_flow.deinit();
    var post_exits: ?std.array_list.Managed(facts.PlacePostState) = null;
    defer if (post_exits) |*exit| exit.deinit();
    try infer.inferLoopPostStates(@enumFromInt(0), loop, &post_flow, &post_exits);
    try std.testing.expect(!post_flow.reachable);
    try std.testing.expect(post_exits == null);

    try infer.inferLoopCapabilities(@enumFromInt(0), loop, &flow, &exits);
    try std.testing.expect(!flow.reachable);
    try std.testing.expect(exits != null);
    exits.?.deinit();
    exits = null;

    try graph.nodes.append(a, .{ .source = source, .ty = null, .content = .break_statement });
    try graph.node_refs.append(a, @enumFromInt(1));
    graph.blocks.items[0].nodes.len = 1;
    post_flow.reachable = true;
    try infer.inferLoopPostStates(@enumFromInt(0), loop, &post_flow, &post_exits);
    try std.testing.expect(post_flow.reachable);
    try std.testing.expect(post_exits == null);

    flow.reachable = true;
    try infer.inferLoopCapabilities(@enumFromInt(0), loop, &flow, &exits);
    try std.testing.expect(flow.reachable);
    try std.testing.expect(exits == null);

    try graph.nodes.append(a, .{ .source = source, .ty = null, .content = .{ .bool_literal = false } });
    try graph.nodes.append(a, .{ .source = source, .ty = null, .content = .{ .if_statement = .{
        .condition = @enumFromInt(2),
        .then_block = @enumFromInt(1),
        .else_block = null,
    } } });
    try graph.node_refs.append(a, @enumFromInt(3));
    try graph.blocks.append(a, .{ .nodes = .{ .start = 0, .len = 1 } });
    graph.blocks.items[0].nodes.start = 1;
    post_flow.reachable = true;
    flow.reachable = true;
    try infer.inferLoopCapabilities(@enumFromInt(0), loop, &flow, &exits);
    try infer.inferLoopPostStates(@enumFromInt(0), loop, &post_flow, &post_exits);
    try std.testing.expect(!flow.reachable);
    try std.testing.expect(!post_flow.reachable);
}

test "safety capability loop equality ignores alternative insertion order" {
    const a = std.testing.allocator;
    var engine = summaries.Engine.init(a);
    defer engine.deinit();
    var infer = Infer.init(a, undefined, &engine);
    defer infer.deinit();
    var left = Infer.CapabilityFlow.init(a);
    defer left.deinit();
    var right = Infer.CapabilityFlow.init(a);
    defer right.deinit();
    const first: Infer.CapabilitySource = .{ .fresh = 0 };
    const second: Infer.CapabilitySource = .{ .fresh = 1 };
    try infer.add_capability_count(&left, first, 0, 1);
    try infer.add_capability_count(&left, second, 0, 2);
    try infer.add_capability_count(&right, second, 0, 2);
    try infer.add_capability_count(&right, first, 0, 1);
    try infer.record_capability_conflict(&left, first, second);
    try infer.record_capability_conflict(&right, second, first);
    try left.addresses.put(@enumFromInt(0), &.{ @enumFromInt(1), @enumFromInt(2) });
    try right.addresses.put(@enumFromInt(0), &.{ @enumFromInt(2), @enumFromInt(1) });
    try std.testing.expect(infer.capabilityLoopStateEqual(&left, &right));
    right.counts.items[0].maximum = 1;
    try std.testing.expect(!infer.capabilityLoopStateEqual(&left, &right));
}

test "opaque relocation summaries retain entry and newly hidden dependencies" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var engine = summaries.Engine.init(a);
    defer engine.deinit();
    var infer = Infer.init(a, undefined, &engine);
    defer infer.deinit();
    var effects = std.array_list.Managed(facts.OpaqueStorageEffect).init(a);
    defer effects.deinit();
    var state = Infer.OpaqueEmptyState.init(a);
    defer state.deinit();
    const source: facts.InputPath = .{ .input_index = 0 };
    const destination: facts.InputPath = .{ .input_index = 1 };
    try infer.recordOpaqueStorageEffect(&effects, source, .{ .input_dependencies = &.{.{ .path = .{ .input_index = 2 } }} });
    try infer.recordOpaqueRelocation(&effects, &state, &.{source}, &.{destination});
    try std.testing.expectEqual(@as(usize, 2), effects.items.len);
    const hidden = effects.items[1].hidden_dependencies;
    try std.testing.expectEqual(@as(u32, 0), hidden.opaque_storage_dependencies[0].input_index);
    try std.testing.expectEqual(@as(u32, 2), hidden.input_dependencies[0].path.input_index);
}

test "numeric projected values retain choices without ownership or validity" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var engine = summaries.Engine.init(allocator);
    defer engine.deinit();
    var infer = Infer.init(allocator, undefined, &engine);
    defer infer.deinit();
    const payload = facts.ValueEffect{
        .fresh_cleanup_obligation = true,
        .input_owned_roots = &.{.{ .input_index = 0 }},
        .input_dependencies = &.{.{ .path = .{ .input_index = 0 }, .validity_only = true }},
        .input_storage_capabilities = &.{.{ .input_index = 1 }},
    };
    const choice = facts.ValueEffect{
        .known_choice_variant = 1,
        .variants = &.{.{ .index = 1, .value = &payload }},
    };
    const effect = try infer.scalar_read_effect(.{ .fields = &.{.{ .index = 2, .value = &choice }} });
    const projected = effect.fields[0].value.*;
    try std.testing.expectEqual(@as(u32, 2), effect.fields[0].index);
    try std.testing.expectEqual(@as(?u32, 1), projected.known_choice_variant);
    try std.testing.expectEqual(@as(usize, 1), projected.variants.len);
    const read = projected.variants[0].value.*;
    try std.testing.expect(!read.fresh_cleanup_obligation);
    try std.testing.expectEqual(@as(usize, 0), read.input_owned_roots.len);
    try std.testing.expectEqual(@as(usize, 0), read.input_dependencies.len);
    try std.testing.expectEqual(@as(usize, 1), read.input_storage_capabilities.len);
}

test "forwarded output preserves unrelated and shared may effects" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var engine = summaries.Engine.init(allocator);
    defer engine.deinit();
    var infer = Infer.init(allocator, undefined, &engine);
    defer infer.deinit();
    const summary = facts.SafetySummary{
        .outputs = &.{ .{}, .{} },
        .input_post_states = &.{
            .{ .target = .{ .input_index = 0 }, .initializedness = .maybe_initialized },
            .{ .target = .{ .input_index = 1 }, .initializedness = .maybe_initialized },
            .{ .target = .{ .input_index = 2 }, .initializedness = .maybe_initialized },
            .{ .target = .{ .input_index = 3 }, .initializedness = .initialized },
        },
        .invalidated_domains = &.{
            .{ .path = .{ .input_index = 0 }, .domain_index = 0 },
            .{ .path = .{ .input_index = 1 }, .domain_index = 0 },
            .{ .path = .{ .input_index = 2 }, .domain_index = 0 },
        },
        .outcome_post_states = &.{
            .{ .output_index = 0, .variant_index = 1, .input_post_states = &.{
                .{ .target = .{ .input_index = 0 }, .initializedness = .moved },
                .{ .target = .{ .input_index = 2 }, .initializedness = .initialized },
            }, .invalidated_domains = &.{
                .{ .path = .{ .input_index = 0 }, .domain_index = 0 },
                .{ .path = .{ .input_index = 2 }, .domain_index = 0 },
            } },
            .{ .output_index = 0, .variant_index = 0, .input_post_states = &.{} },
            .{ .output_index = 1, .variant_index = 1, .input_post_states = &.{
                .{ .target = .{ .input_index = 1 }, .initializedness = .moved },
                .{ .target = .{ .input_index = 2 }, .initializedness = .initialized },
            }, .invalidated_domains = &.{
                .{ .path = .{ .input_index = 1 }, .domain_index = 0 },
                .{ .path = .{ .input_index = 2 }, .domain_index = 0 },
            } },
        },
    };
    const preserving = try infer.selectForwardedEffects(summary, summary.outcome_post_states[1]);
    try std.testing.expectEqual(@as(usize, 3), preserving.input_post_states.len);
    try std.testing.expect(infer.findInputPostState(preserving.input_post_states, .{ .input_index = 0 }) == null);
    try std.testing.expectEqual(.maybe_initialized, infer.findInputPostState(preserving.input_post_states, .{ .input_index = 1 }).?.initializedness);
    try std.testing.expectEqual(.maybe_initialized, infer.findInputPostState(preserving.input_post_states, .{ .input_index = 2 }).?.initializedness);
    try std.testing.expectEqual(@as(usize, 2), preserving.invalidated_domains.len);
    const moving = try infer.selectForwardedEffects(summary, summary.outcome_post_states[0]);
    try std.testing.expectEqual(.moved, infer.findInputPostState(moving.input_post_states, .{ .input_index = 0 }).?.initializedness);
    try std.testing.expectEqual(.maybe_initialized, infer.findInputPostState(moving.input_post_states, .{ .input_index = 2 }).?.initializedness);
}

test "virtual safety contract scalar summaries require no concrete implementations" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var graph: graph_mod.GlobalSemanticGraph = .{};
    defer graph.deinit(allocator);
    var engine = summaries.Engine.init(allocator);
    defer engine.deinit();
    var infer = Infer.init(allocator, &graph, &engine);
    defer infer.deinit();
    const source: primitives.SourceRef = .{ .file_index = 0, .offset = 0 };
    try graph.types.appendSlice(allocator, &.{ .{ .builtin = .Int32 }, .{ .nominal = @enumFromInt(0) }, .{ .nominal = @enumFromInt(1) } });
    try graph.fields.append(allocator, .{ .name = .{ .start = 0, .len = 0 }, .ty = @enumFromInt(0), .source = source });
    try graph.type_definitions.appendSlice(allocator, &.{
        .{ .source = source, .struct_fields = .{ .start = 0, .len = 1 } },
        .{ .source = source, .struct_fields = .{ .start = 0, .len = 0 } },
    });
    try graph.virtual_registries.append(allocator, .{
        .receiver_input_index = 1,
        .contract_input_count = 2,
        .safety_contract = .{ .output_count = 1, .source = .{ .file_index = 0, .offset = 0 }, .dependencies = &.{.{ .output_index = 0, .input_index = 1 }} },
    });
    try std.testing.expectError(error.InvalidContractOutput, infer.virtualSummary(@enumFromInt(0)));
    graph.virtual_registries.items[0].contract_output_type = @enumFromInt(2);
    try std.testing.expectError(error.InvalidContractOutput, infer.virtualSummary(@enumFromInt(0)));
    graph.virtual_registries.items[0].contract_output_type = @enumFromInt(1);
    const first = (try infer.virtualSummary(@enumFromInt(0))).?;
    try std.testing.expectEqual(@as(usize, 2), first.required_live_inputs.len);
    try std.testing.expectEqual(@as(u32, 1), first.outputs[0].input_receiver_values[0].input_index);
    try std.testing.expectEqual(@as(usize, 0), first.outputs[0].input_dependencies.len);
    graph.virtual_registries.items[0].safety_contract.?.general_conditions = true;
    infer.virtual_summaries.clearRetainingCapacity();
    const general = (try infer.virtualSummary(@enumFromInt(0))).?;
    try std.testing.expect(summaries.summaryEql(first, general));
    var declaration = graph.virtual_registries.items[0].safety_contract.?;
    declaration.output_count = 0;
    declaration.general_conditions = false;
    declaration.dependencies = &.{};
    declaration.invalidates = &.{0};
    graph.virtual_registries.items[0].safety_contract = declaration;
    graph.virtual_registries.items[0].contract_output_type = @enumFromInt(2);
    infer.virtual_summaries.clearRetainingCapacity();
    const invalidating = (try infer.virtualSummary(@enumFromInt(0))).?;
    try std.testing.expectEqual(@as(usize, 1), invalidating.input_post_states.len);
    try std.testing.expectEqual(@as(u32, 0), invalidating.input_post_states[0].target.input_index);
    try std.testing.expect(invalidating.input_post_states[0].refreshes_storage_generation);
    try std.testing.expect(!invalidating.input_post_states[0].ends_previous_roots);
    graph.virtual_registries.items[0].safety_contract.?.general_conditions = true;
    infer.virtual_summaries.clearRetainingCapacity();
    try std.testing.expect(summaries.summaryEql(invalidating, (try infer.virtualSummary(@enumFromInt(0))).?));

    // Both selector forms lower the same unconditional storage guarantees.
    declaration.consumed_inputs = &.{2};
    declaration.relocations = &.{.{ .destination = 4, .source = 3 }};
    declaration.retained_inputs = &.{.{ .storage = .{ .input_index = 6 }, .input = 5 }};
    declaration.invalidated_domains = &.{.{ .input_index = 6, .domain_index = 0 }};
    declaration.emptied_inputs = &.{.{ .input_index = 6 }};
    graph.virtual_registries.items[0].contract_input_count = 7;
    graph.virtual_registries.items[0].safety_contract = declaration;
    infer.virtual_summaries.clearRetainingCapacity();
    const transitions = (try infer.virtualSummary(@enumFromInt(0))).?;
    try std.testing.expectEqual(@as(usize, 5), transitions.input_post_states.len);
    try std.testing.expectEqual(@as(usize, 6), transitions.required_live_inputs.len);
    try std.testing.expectEqual(@as(usize, 1), transitions.opaque_storage_effects.len);
    graph.virtual_registries.items[0].safety_contract.?.general_conditions = true;
    infer.virtual_summaries.clearRetainingCapacity();
    try std.testing.expect(summaries.summaryEql(transitions, (try infer.virtualSummary(@enumFromInt(0))).?));

    try std.testing.expect(transitions.unknown_access);
    declaration.bounded_access = true;
    declaration.access_bounds = &.{ .{ .input_index = 0 }, .{ .input_index = 1, .write = true } };
    graph.virtual_registries.items[0].safety_contract = declaration;
    infer.virtual_summaries.clearRetainingCapacity();
    const bounded = (try infer.virtualSummary(@enumFromInt(0))).?;
    try std.testing.expect(!bounded.unknown_access);
    try std.testing.expectEqual(@as(usize, 2), bounded.input_accesses.len);
    try std.testing.expectEqual(facts.AccessMode.read, bounded.input_accesses[0].mode);
    try std.testing.expectEqual(facts.AccessMode.write, bounded.input_accesses[1].mode);
}

test "reference loads retain the slot recipe without inheriting its backing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var graph: graph_mod.GlobalSemanticGraph = .{};
    defer graph.deinit(a);
    const source: primitives.SourceRef = .{ .file_index = 0, .offset = 0 };
    const slot_ty: graph_mod.GlobalTypeId = @enumFromInt(2);
    const value_ty: graph_mod.GlobalTypeId = @enumFromInt(1);
    try graph.types.appendSlice(a, &.{
        .{ .builtin = .Int32 },
        .{ .pointer = .{ .child = @enumFromInt(0), .mutability = .read_only } },
        .{ .pointer = .{ .child = value_ty, .mutability = .read_only } },
    });
    try graph.bindings.append(a, .{ .name = .{ .start = 0, .len = 0 }, .source = source, .ty = slot_ty, .mutability = .constant });
    try graph.fields.append(a, .{ .name = .{ .start = 0, .len = 0 }, .source = source, .ty = slot_ty });
    try graph.binding_refs.append(a, @enumFromInt(0));
    try graph.functions.append(a, .{ .declaration = @enumFromInt(0), .input = .{ .start = 0, .len = 1 }, .output = .{ .start = 0, .len = 0 }, .input_bindings = .{ .start = 0, .len = 1 } });
    try graph.nodes.appendSlice(a, &.{
        .{ .source = source, .ty = slot_ty, .content = .{ .binding_use = @enumFromInt(0) } },
        .{ .source = source, .ty = value_ty, .content = .{ .dereference = .{ .pointer = @enumFromInt(0), .ty = value_ty, .pointer_type = slot_ty } } },
    });
    var engine = summaries.Engine.init(a);
    defer engine.deinit();
    var infer = Infer.init(a, &graph, &engine);
    defer infer.deinit();
    const slot: facts.InputPath = .{ .input_index = 0 };
    const effect = try infer.inferOpaqueRead(@enumFromInt(0), @enumFromInt(1), @enumFromInt(0), null, .{
        .reference_relation = .{ .source = slot, .grade = .backing },
    });
    try std.testing.expect(effect.reference_relation == null);
    try std.testing.expectEqual(@as(usize, 1), effect.input_place_values.len);
    try std.testing.expect(effect.input_place_values[0].eql(slot));
}

test "validity-only transfer retains loaded input anchor paths" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var engine = summaries.Engine.init(allocator);
    defer engine.deinit();
    var inference = Infer.init(allocator, undefined, &engine);
    defer inference.deinit();
    const projections = [_]facts.Projection{.{ .field = 3 }};
    const path = facts.InputPath{ .input_index = 0, .projections = &projections };
    const effect = try inference.validityOnlyEffect(.{ .input_place_values = &.{path} });
    try std.testing.expectEqual(@as(usize, 1), effect.input_dependencies.len);
    try std.testing.expect(effect.input_dependencies[0].validity_only);
    try std.testing.expect(!effect.input_dependencies[0].transfers_ownership);
    try std.testing.expectEqualDeep(path, effect.input_dependencies[0].path);
    try std.testing.expectEqual(@as(usize, 0), effect.input_place_values.len);
    const projected = try inference.projectValueEffect(effect, .{ .field = 7 });
    try std.testing.expectEqualDeep(path, projected.input_dependencies[0].path);
    // Moving a value transfers its owners, never the lifetime anchors it borrows.
    const moved = try inference.withOwnershipTransfer(effect);
    try std.testing.expect(moved.input_dependencies[0].validity_only);
    try std.testing.expect(!moved.input_dependencies[0].transfers_ownership);
    const owner = try inference.withOwnershipTransfer(.{
        .input_dependencies = &.{.{ .path = path }},
    });
    try std.testing.expect(owner.input_dependencies[0].transfers_ownership);
}

test "array summary projections select and merge element effects" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var engine = summaries.Engine.init(allocator);
    defer engine.deinit();
    var inference = Infer.init(allocator, undefined, &engine);
    defer inference.deinit();

    const foreign = facts.ValueEffect{ .foreign_storage = true };
    const local = facts.ValueEffect{ .input_dependencies = &.{.{ .path = .{ .input_index = 2 } }} };
    const array = facts.ValueEffect{ .fields = &.{
        .{ .index = 0, .value = &foreign },
        .{ .index = 1, .value = &local },
    } };
    const first = try inference.projectValueEffect(array, .{ .static_index = 0 });
    try std.testing.expect(first.foreign_storage);
    try std.testing.expectEqual(@as(usize, 0), first.input_dependencies.len);
    const second = try inference.projectValueEffect(array, .{ .static_index = 1 });
    try std.testing.expect(!second.foreign_storage);
    try std.testing.expectEqualDeep(local.input_dependencies, second.input_dependencies);
    const dynamic = try inference.projectValueEffect(array, .dynamic_index);
    try std.testing.expect(dynamic.foreign_storage);
    try std.testing.expectEqualDeep(local.input_dependencies, dynamic.input_dependencies);
    try std.testing.expectEqual(@as(usize, 0), dynamic.fresh_storage_capabilities.len);

    // A uniform foreign array can keep its marker on the aggregate instead
    // of allocating metadata for every element. Individual writes add fields.
    const uniform = facts.ValueEffect{ .foreign_storage = true, .fields = &.{.{ .index = 1, .value = &local }} };
    try std.testing.expect((try inference.projectValueEffect(uniform, .dynamic_index)).foreign_storage);
    try std.testing.expect((try inference.projectValueEffect(.{ .foreign_storage = true }, .{ .static_index = 5 })).foreign_storage);
}

test "dynamic array selection needs complete receiver evidence" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var engine = summaries.Engine.init(a);
    defer engine.deinit();
    var infer = Infer.init(a, undefined, &engine);
    defer infer.deinit();
    const shared: facts.ValueEffect = .{ .concurrent_receiver = true };
    const array: facts.ValueEffect = .{ .fields = &.{.{ .index = 0, .value = &shared }} };
    try std.testing.expect((try infer.joinArrayElementEffects(array, 1)).concurrent_receiver);
    try std.testing.expect(!(try infer.joinArrayElementEffects(array, 2)).concurrent_receiver);
    try std.testing.expect(!(try infer.projectValueEffect(array, .dynamic_index)).concurrent_receiver);
    try std.testing.expect((try infer.projectValueEffect(array, .{ .static_index = 0 })).concurrent_receiver);
}

test "a field observed in one alternative is not evidence about the other" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var graph: graph_mod.GlobalSemanticGraph = .{};
    defer graph.deinit(a);
    var engine = summaries.Engine.init(a);
    defer engine.deinit();
    var infer = Infer.init(a, &graph, &engine);
    defer infer.deinit();

    const shared: facts.ValueEffect = .{ .concurrent_receiver = true };
    const record: facts.ValueEffect = .{ .fields = &.{.{ .index = 0, .value = &shared }} };
    const combined = try infer.mergeValueEffects(record, .{});
    try std.testing.expect((try infer.projectValueEffect(combined, .{ .field = 0 })).concurrent_receiver);
    for ([_][2]facts.ValueEffect{ .{ record, .{} }, .{ .{}, record } }) |alternatives| {
        const joined = try infer.joinStorageAlternatives(null, alternatives[0], alternatives[1]);
        try std.testing.expect(!(try infer.projectValueEffect(joined, .{ .field = 0 })).concurrent_receiver);
    }
}

test "large numeric literals keep no per-element summary records" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var graph: graph_mod.GlobalSemanticGraph = .{};
    defer graph.deinit(allocator);
    try graph.nodes.append(allocator, .{ .source = .{ .file_index = 0, .offset = 0 }, .ty = null, .content = .{ .int_literal = 0 } });
    try graph.node_refs.resize(allocator, 65536);
    @memset(graph.node_refs.items, @enumFromInt(0));
    try graph.nodes.append(allocator, .{
        .source = .{ .file_index = 0, .offset = 0 },
        .ty = null,
        .content = .{ .list_literal = .{ .elements = .{ .start = 0, .len = 65536 } } },
    });
    var engine = summaries.Engine.init(allocator);
    defer engine.deinit();
    var inference = Infer.init(allocator, &graph, &engine);
    defer inference.deinit();
    var evaluated = Infer.EvaluatedValues.init(allocator);
    defer evaluated.deinit();
    inference.evaluated_values = &evaluated;
    const value = try inference.evaluateExpression(@enumFromInt(0), @enumFromInt(1), null);
    try std.testing.expectEqual(@as(usize, 1), evaluated.count());
    try std.testing.expect(facts.isEmptyValue(value));
    try std.testing.expect(facts.isEmptyValue(try inference.mergeValueEffects(value, value)));
}

fn appendDomain(list: *std.array_list.Managed(facts.InputDomain), domain: facts.InputDomain) !void {
    for (list.items) |existing|
        if (existing.domain_index == domain.domain_index and existing.path.eql(domain.path)) return;
    try list.append(domain);
}

test "no-result summaries avoid self scheduling and retain recursive dependencies" {
    const allocator = std.testing.allocator;
    var graph: graph_mod.GlobalSemanticGraph = .{};
    defer graph.deinit(allocator);
    const source: primitives.SourceRef = .{ .file_index = 0, .offset = 0 };
    const name = try graph.addString(allocator, "value");
    try graph.types.appendSlice(allocator, &.{
        .{ .builtin = .Int32 },
        .{ .pointer = .{ .child = @enumFromInt(0), .mutability = .read_only } },
    });
    try graph.bindings.append(allocator, .{ .name = name, .source = source, .ty = @enumFromInt(1), .mutability = .constant });
    try graph.binding_refs.append(allocator, @enumFromInt(0));
    try graph.fields.append(allocator, .{ .name = name, .source = source, .ty = @enumFromInt(1) });
    try graph.nodes.appendSlice(allocator, &.{
        .{ .source = source, .ty = @enumFromInt(1), .content = .{ .binding_use = @enumFromInt(0) } },
        .{ .source = source, .ty = @enumFromInt(0), .content = .{ .dereference = .{ .pointer = @enumFromInt(0), .ty = @enumFromInt(0), .pointer_type = @enumFromInt(1) } } },
        .{ .source = source, .ty = null, .content = .{ .struct_value_literal = .{ .fields = .{ .start = 0, .len = 1 } } } },
        .{ .source = source, .ty = null, .content = .{ .function_call = .{ .callee = @enumFromInt(0), .input = @enumFromInt(2) } } },
    });
    try graph.value_fields.append(allocator, .{ .name = name, .value = @enumFromInt(0) });
    try graph.node_refs.appendSlice(allocator, &.{ @enumFromInt(1), @enumFromInt(3) });
    try graph.blocks.append(allocator, .{ .nodes = .{ .start = 0, .len = 1 } });
    try graph.declarations.append(allocator, .{ .kind = .function, .name = name, .source = source });
    try graph.functions.append(allocator, .{
        .declaration = @enumFromInt(0),
        .input = .{ .start = 0, .len = 1 },
        .output = .{ .start = 0, .len = 0 },
        .input_bindings = .{ .start = 0, .len = 1 },
        .body = @enumFromInt(0),
    });
    for (0..2) |recursive| {
        graph.blocks.items[0].nodes.len = if (recursive == 0) 1 else 2;
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        var engine = summaries.Engine.init(arena.allocator());
        defer engine.deinit();
        var infer = Infer.init(arena.allocator(), &graph, &engine);
        defer infer.deinit();
        try infer.inferSafetySummariesFixedPoint();
        const summary = engine.summaries.get(@enumFromInt(0)).?;
        try std.testing.expectEqual(@as(usize, 1), summary.required_live_inputs.len);
        try std.testing.expectEqual(@as(u32, 0), summary.required_live_inputs[0].input_index);
        try std.testing.expectEqual(@as(u64, if (recursive == 0) 1 else 2), infer.evaluations);
        try expectGlobalReseedingStable(&infer);
    }
}

test "definite aggregate replacement renews embedded post-states but preserves borrowed effects" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var graph: graph_mod.GlobalSemanticGraph = .{};
    defer graph.deinit(allocator);
    var engine = summaries.Engine.init(allocator);
    defer engine.deinit();
    var inference = Infer.init(allocator, &graph, &engine);
    defer inference.deinit();
    var states = std.array_list.Managed(facts.PlacePostState).init(allocator);
    defer states.deinit();
    const child = facts.InputPath{ .input_index = 0, .projections = &.{.{ .field = 0 }} };
    const borrowed = facts.InputPath{ .input_index = 0, .projections = &.{ .{ .field = 1 }, .dereference } };
    try inference.recordInputPostState(&states, &.{child}, .{ .deinitialized = true }, .{}, true, false, false, false, .preserved);
    try inference.recordInputPostState(&states, &.{borrowed}, .{ .deinitialized = true }, .{}, true, false, false, false, .preserved);
    try inference.recordInputPostState(&states, &.{.{ .input_index = 0 }}, .{ .initialized = true }, .{}, false, false, false, false, .definite);
    try std.testing.expectEqual(.initialized, states.items[0].initializedness);
    try std.testing.expectEqual(.definite, states.items[0].initialization);
    try std.testing.expect(states.items[0].ends_previous_roots);
    try std.testing.expect(states.items[0].refreshes_storage_generation);
    try std.testing.expectEqual(.deinitialized, states.items[1].initializedness);
}

fn capabilityFlowCloneFailures(allocator: std.mem.Allocator) !void {
    var source = Infer.CapabilityFlow.init(std.testing.allocator);
    defer source.deinit();
    try source.bindings.put(@enumFromInt(0), &facts.empty_value_effect);
    try source.calls.put(source.counts.allocator, @enumFromInt(1), {});
    try source.addresses.put(@enumFromInt(2), &.{@enumFromInt(3)});
    try source.counts.append(.{ .source = .{ .fresh = 7 }, .minimum = 1, .maximum = 1 });
    var result = try source.clone(allocator);
    defer result.deinit();
    try std.testing.expectEqual(@as(usize, 1), result.bindings.count());
    try std.testing.expectEqual(@as(usize, 1), result.calls.count());
    try std.testing.expectEqual(@as(usize, 1), result.addresses.count());
}

test "capability branch joins only cache calls evaluated on both paths" {
    const a = std.testing.allocator;
    var infer: Infer = undefined;
    infer.allocator = a;
    var left = Infer.CapabilityFlow.init(a);
    defer left.deinit();
    var right = Infer.CapabilityFlow.init(a);
    defer right.deinit();
    var joined = Infer.CapabilityFlow.init(a);
    defer joined.deinit();
    const common: graph_mod.GlobalNodeId = @enumFromInt(0);
    const conditional: graph_mod.GlobalNodeId = @enumFromInt(1);
    try left.calls.put(a, common, {});
    try right.calls.put(a, common, {});
    try left.calls.put(a, conditional, {});
    try infer.join_capability_flows(&joined, &left, &right);
    try std.testing.expectEqualSlices(graph_mod.GlobalNodeId, &.{common}, joined.calls.keys());
}

test "capability flow cloning preserves initialized maps on allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, capabilityFlowCloneFailures, .{});
}

fn clonePartitionedPostFlow(allocator: std.mem.Allocator) !void {
    const a = std.testing.allocator;
    var source = Infer.InputPostStateFlow.init(a);
    defer source.deinit();
    try source.states.append(.{ .target = .{ .input_index = 0 }, .initializedness = .initialized });
    try source.alternatives.ensureTotalCapacity(2);
    var selected = Infer.InputPostStateFlow.init(a);
    selected.outcome = .selected;
    source.alternatives.appendAssumeCapacity(selected);
    var other = Infer.InputPostStateFlow.init(a);
    other.outcome = .other;
    source.alternatives.appendAssumeCapacity(other);
    try source.alternatives.items[0].states.append(.{ .target = .{ .input_index = 0 }, .initializedness = .initialized });
    try source.alternatives.items[1].domains.append(.{ .path = .{ .input_index = 1 }, .domain_index = 0 });
    var copied = try source.clone(allocator);
    defer copied.deinit();
    try std.testing.expectEqual(@as(usize, 2), copied.alternatives.items.len);
    copied.alternatives.items[0].states.clearRetainingCapacity();
    try std.testing.expectEqual(@as(usize, 1), source.alternatives.items[0].states.items.len);
}

test "outcome partitions clone independently under allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, clonePartitionedPostFlow, .{});
}

test "access effects retain nested referents, earlier aliases and transitive writes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var graph: graph_mod.GlobalSemanticGraph = .{};
    defer graph.deinit(a);
    const name = try graph.addString(a, "value");
    const source: primitives.SourceRef = .{ .file_index = 0, .offset = 0 };
    const int: graph_mod.GlobalTypeId = @enumFromInt(0);
    const pointer: graph_mod.GlobalTypeId = @enumFromInt(1);
    const box: graph_mod.GlobalTypeId = @enumFromInt(2);
    try graph.types.appendSlice(a, &.{
        .{ .builtin = .Int32 },
        .{ .pointer = .{ .child = int, .mutability = .read_write } },
        .{ .structural = .{ .fields = .{ .start = 0, .len = 1 } } },
    });
    for ([_]graph_mod.GlobalTypeId{ pointer, box, pointer, pointer }) |ty|
        try graph.fields.append(a, .{ .name = name, .ty = ty, .source = source });
    for ([_]graph_mod.GlobalTypeId{ box, pointer, pointer, pointer }) |ty|
        try graph.bindings.append(a, .{ .name = name, .ty = ty, .source = source, .mutability = .variable });
    try graph.binding_refs.appendSlice(a, &.{ @enumFromInt(0), @enumFromInt(1), @enumFromInt(3) });
    for (0..2) |_| try graph.declarations.append(a, .{ .kind = .function, .name = name, .source = source });
    try graph.functions.appendSlice(a, &.{
        .{ .declaration = @enumFromInt(0), .input = .{ .start = 1, .len = 2 }, .output = .{ .start = 0, .len = 0 }, .input_bindings = .{ .start = 0, .len = 2 }, .output_bindings = .{ .start = 0, .len = 0 }, .body = @enumFromInt(0) },
        .{ .declaration = @enumFromInt(1), .input = .{ .start = 3, .len = 1 }, .output = .{ .start = 0, .len = 0 }, .input_bindings = .{ .start = 2, .len = 1 }, .output_bindings = .{ .start = 0, .len = 0 }, .body = @enumFromInt(1) },
    });
    // wrapper(box, other): alias = box.value; read(alias); alias = other;
    // write(alias). Both possible referents must survive alias reassignment.
    try graph.nodes.appendSlice(a, &.{
        .{ .source = source, .ty = box, .content = .{ .binding_use = @enumFromInt(0) } },
        .{ .source = source, .ty = pointer, .content = .{ .struct_field_access = .{ .value = @enumFromInt(0), .field_name = name, .field_index = 0 } } },
        .{ .source = source, .ty = null, .content = .{ .binding_declaration = @enumFromInt(2) } },
        .{ .source = source, .ty = pointer, .content = .{ .binding_use = @enumFromInt(2) } },
        .{ .source = source, .ty = int, .content = .{ .dereference = .{ .pointer = @enumFromInt(3), .ty = int, .pointer_type = pointer } } },
        .{ .source = source, .ty = pointer, .content = .{ .binding_use = @enumFromInt(1) } },
        .{ .source = source, .ty = null, .content = .{ .assignment = .{ .binding = @enumFromInt(2), .value = @enumFromInt(5) } } },
        .{ .source = source, .ty = null, .content = .{ .struct_value_literal = .{ .fields = .{ .start = 0, .len = 1 } } } },
        .{ .source = source, .ty = null, .content = .{ .function_call = .{ .callee = @enumFromInt(1), .input = @enumFromInt(7) } } },
        .{ .source = source, .ty = pointer, .content = .{ .binding_use = @enumFromInt(3) } },
        .{ .source = source, .ty = int, .content = .{ .int_literal = 7 } },
        .{ .source = source, .ty = null, .content = .{ .pointer_assignment = .{ .pointer = @enumFromInt(9), .value = @enumFromInt(10) } } },
    });
    graph.bindings.items[2].initialization = @enumFromInt(1);
    try graph.value_fields.append(a, .{ .name = name, .value = @enumFromInt(3) });
    try graph.node_refs.appendSlice(a, &.{ @enumFromInt(2), @enumFromInt(4), @enumFromInt(6), @enumFromInt(8), @enumFromInt(11) });
    try graph.blocks.appendSlice(a, &.{
        .{ .nodes = .{ .start = 0, .len = 4 } },
        .{ .nodes = .{ .start = 4, .len = 1 } },
    });
    var engine = summaries.Engine.init(a);
    defer engine.deinit();
    var infer = Infer.init(a, &graph, &engine);
    defer infer.deinit();
    try infer.inferSafetySummariesFixedPoint();
    const leaf = engine.summaries.get(@enumFromInt(1)).?;
    try std.testing.expect(!leaf.unknown_access);
    try std.testing.expectEqual(@as(usize, 1), leaf.input_accesses.len);
    try std.testing.expectEqual(.write, leaf.input_accesses[0].mode);
    try std.testing.expectEqual(@as(u32, 0), leaf.input_accesses[0].target.input_index);
    const wrapper = engine.summaries.get(@enumFromInt(0)).?;
    try std.testing.expect(!wrapper.unknown_access);
    try std.testing.expectEqual(@as(usize, 2), wrapper.input_accesses.len);
    var nested = false;
    var other = false;
    for (wrapper.input_accesses) |access| {
        try std.testing.expectEqual(.write, access.mode);
        if (access.target.input_index == 0) {
            nested = summaries.inputPathEql(access.target, .{ .input_index = 0, .projections = &.{ .{ .field = 0 }, .dereference } });
        } else if (access.target.input_index == 1) other = access.target.projections.len == 0;
    }
    try std.testing.expect(nested and other);
    try expectGlobalReseedingStable(&infer);

    // Replacing the leaf write with a read must not require write authority
    // merely because its parameter is a mutable reference.
    graph.nodes.items[11].content = .{ .dereference = .{ .pointer = @enumFromInt(9), .ty = int, .pointer_type = pointer } };
    graph.nodes.items[11].ty = int;
    var read_engine = summaries.Engine.init(a);
    defer read_engine.deinit();
    var read_infer = Infer.init(a, &graph, &read_engine);
    defer read_infer.deinit();
    try read_infer.inferSafetySummariesFixedPoint();
    const reads = read_engine.summaries.get(@enumFromInt(0)).?;
    try std.testing.expect(!reads.unknown_access);
    try std.testing.expectEqual(@as(usize, 2), reads.input_accesses.len);
    for (reads.input_accesses) |access| try std.testing.expectEqual(.read, access.mode);
    try expectGlobalReseedingStable(&read_infer);
}

test "returned receipts prevent completion only in their selected outcome" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var engine = summaries.Engine.init(a);
    defer engine.deinit();
    var infer = Infer.init(a, undefined, &engine);
    defer infer.deinit();
    const path: facts.InputPath = .{ .input_index = 1, .projections = &.{.{ .field = 2 }} };
    const receipt: facts.ValueEffect = .{ .input_execution_receipts = &.{path} };
    const empty: facts.ValueEffect = .{};
    const output: facts.ValueEffect = .{
        .input_execution_receipts = &.{path},
        .variants = &.{ .{ .index = 0, .value = &receipt }, .{ .index = 1, .value = &empty } },
    };
    try std.testing.expectEqual(@as(usize, 0), (try infer.filterReturnedExecutionCompletions(&.{output}, &.{path}, null)).len);
    try std.testing.expectEqual(@as(usize, 0), (try infer.filterReturnedExecutionCompletions(&.{output}, &.{path}, .{ .output_index = 0, .variant_index = 0 })).len);
    try std.testing.expectEqual(@as(usize, 1), (try infer.filterReturnedExecutionCompletions(&.{output}, &.{path}, .{ .output_index = 0, .variant_index = 1 })).len);
}

test "opaque retention preserves receipts and prevents false completion" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var engine = summaries.Engine.init(a);
    defer engine.deinit();
    var infer = Infer.init(a, undefined, &engine);
    defer infer.deinit();
    const retained: facts.InputPath = .{ .input_index = 1, .projections = &.{.{ .field = 2 }} };
    const unrelated: facts.InputPath = .{ .input_index = 1, .projections = &.{.{ .field = 3 }} };
    const input: facts.ValueEffect = .{ .input_execution_receipts = &.{retained} };
    const hidden = try infer.dependencyOnlyEffect(.{ .fields = &.{.{ .index = 0, .value = &input }} });
    try std.testing.expectEqual(@as(usize, 1), hidden.fields[0].value.input_execution_receipts.len);
    const completions = try infer.filterRetainedExecutionCompletions(
        &.{.{ .storage = .{ .input_index = 0 }, .hidden_dependencies = hidden }},
        &.{ retained, unrelated },
    );
    try std.testing.expectEqual(@as(usize, 1), completions.len);
    try std.testing.expect(summaries.inputPathEql(unrelated, completions[0]));
}

test "temporal alias preconditions survive guarded summary selection" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var graph: graph_mod.GlobalSemanticGraph = .{};
    defer graph.deinit(a);
    var engine = summaries.Engine.init(a);
    defer engine.deinit();
    var infer = Infer.init(a, &graph, &engine);
    defer infer.deinit();
    const branch: facts.SafetySummary = .{};
    const initial: facts.SafetySummary = .{ .guarded_effects = &.{.{ .conditions = .{}, .effects = &branch }} };
    const pair: facts.StorageObservationConflict = .{
        .incompatible = .{ .input_index = 0 },
        .observed = .{ .input_index = 1, .projections = &.{.{ .field = 2 }} },
        .kind = .concurrent_access,
    };
    const bounded = try infer.withAliasConflicts(initial, &.{pair}, a);
    try std.testing.expectEqual(@as(usize, 1), bounded.storage_observation_conflicts.len);
    const guarded = bounded.guarded_effects[0].effects.storage_observation_conflicts;
    try std.testing.expectEqual(@as(usize, 1), guarded.len);
    try std.testing.expectEqual(pair.kind, guarded[0].kind);
    try std.testing.expect(summaries.inputPathEql(pair.observed, guarded[0].observed));
    try std.testing.expectEqual(@as(usize, 0), initial.guarded_effects[0].effects.storage_observation_conflicts.len);
}

test "acquisition origin selectors compose without establishment permissions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var graph: graph_mod.GlobalSemanticGraph = .{};
    defer graph.deinit(a);
    var engine = summaries.Engine.init(a);
    defer engine.deinit();
    var inference = Infer.init(a, &graph, &engine);
    defer inference.deinit();
    const origin: facts.ValueEffect = .{ .input_acquisition_origins = &.{.{ .input_index = 0 }}, .fresh_acquisition_origins = &.{7} };
    try std.testing.expect(Infer.requiresOutputSubstitution(origin));
    const scalar = try inference.scalar_storage_effect(origin);
    try std.testing.expect(summaries.valueEffectEql(origin, scalar));
    try std.testing.expectEqual(@as(usize, 0), scalar.input_storage_capabilities.len);
    try std.testing.expectEqual(@as(usize, 0), scalar.fresh_storage_capabilities.len);
    const merged = try inference.mergeValueEffects(origin, origin);
    try std.testing.expect(summaries.valueEffectEql(origin, merged));
    const projected = try inference.projectValueEffect(origin, .{ .field = 1 });
    try std.testing.expectEqual(@as(usize, 1), projected.input_acquisition_origins[0].projections.len);
    try std.testing.expectEqual(@as(usize, 0), projected.input_storage_capabilities.len);
    const rebound = try inference.rebaseFreshSources(origin, @enumFromInt(2));
    try std.testing.expectEqual(@as(usize, 1), rebound.fresh_acquisition_origins.len);
    try std.testing.expectEqual(@as(usize, 0), rebound.fresh_storage_capabilities.len);
}

test "capability presence requirements survive branch joins and composition" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var graph: graph_mod.GlobalSemanticGraph = .{};
    defer graph.deinit(a);
    var engine = summaries.Engine.init(a);
    defer engine.deinit();
    var infer = Infer.init(a, &graph, &engine);
    defer infer.deinit();
    var required = Infer.CapabilityFlow.init(a);
    defer required.deinit();
    var empty = Infer.CapabilityFlow.init(a);
    defer empty.deinit();
    var joined = Infer.CapabilityFlow.init(a);
    defer joined.deinit();
    const source: Infer.CapabilitySource = .{ .input = .{ .input_index = 0 } };
    try infer.require_capability_source(&required, source);
    try infer.join_capability_flows(&joined, &required, &empty);
    try std.testing.expectEqual(@as(usize, 1), joined.counts.items.len);
    try std.testing.expect(joined.counts.items[0].requires_authorization);
    try std.testing.expectEqual(@as(u2, 0), joined.counts.items[0].maximum);
    try infer.add_capability_count(&empty, source, 1, 1);
    try infer.apply_capability_flow(&empty, &joined);
    try std.testing.expectEqual(@as(usize, 1), empty.counts.items.len);
    try std.testing.expect(empty.counts.items[0].requires_authorization);
    try std.testing.expectEqual(@as(u2, 1), empty.counts.items[0].maximum);
    try infer.join_capability_flows(&joined, &required, &empty);
    try std.testing.expect(joined.counts.items[0].requires_authorization);
}

test "return alternatives preserve capability coverage without poisoning distinct outcomes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var graph: graph_mod.GlobalSemanticGraph = .{};
    defer graph.deinit(a);
    var engine = summaries.Engine.init(a);
    defer engine.deinit();
    var infer = Infer.init(a, &graph, &engine);
    defer infer.deinit();
    const acquired: facts.ValueEffect = .{ .fresh_storage_capabilities = &.{1} };
    const other: facts.ValueEffect = .{ .fresh_storage_capabilities = &.{2} };
    const combined = try infer.mergeValueEffects(acquired, .{});
    try std.testing.expect(!combined.storage_capability_incomplete);
    const partial = try infer.joinStorageAlternatives(null, acquired, .{});
    try std.testing.expect(partial.storage_capability_incomplete);
    try std.testing.expectEqual(@as(usize, 1), partial.fresh_storage_capabilities.len);
    try std.testing.expect((try infer.joinStorageAlternatives(null, .{}, acquired)).storage_capability_incomplete);
    try std.testing.expect(!(try infer.joinStorageAlternatives(null, acquired, other)).storage_capability_incomplete);
    const success: facts.ValueEffect = .{ .variants = &.{.{ .index = 0, .value = &acquired }}, .known_choice_variant = 0 };
    const failure: facts.ValueEffect = .{ .variants = &.{.{ .index = 1, .value = &.{} }}, .known_choice_variant = 1 };
    const outcomes = try infer.joinStorageAlternatives(null, success, failure);
    try std.testing.expect(!outcomes.storage_capability_incomplete);
    try std.testing.expect(!(try infer.projectValueEffect(outcomes, .{ .variant = 0 })).storage_capability_incomplete);
    const record: facts.ValueEffect = .{ .fields = &.{.{ .index = 0, .value = &acquired }} };
    const missing: facts.ValueEffect = .{ .fields = &.{.{ .index = 0, .value = &.{} }} };
    const records = try infer.joinStorageAlternatives(null, record, missing);
    try std.testing.expect((try infer.projectValueEffect(records, .{ .field = 0 })).storage_capability_incomplete);
}

test "region locating reads cannot replace an intermediate domain" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var graph: graph_mod.GlobalSemanticGraph = .{};
    defer graph.deinit(a);
    var engine = summaries.Engine.init(a);
    defer engine.deinit();
    var inference = Infer.init(a, &graph, &engine);
    defer inference.deinit();
    const enclosing = facts.InputPath{ .input_index = 0, .projections = &.{.{ .field = 3 }} };
    var ordinary = Infer.AccessEffects.init(a);
    inference.access_sink = &ordinary;
    try inference.recordRegionLocatingReads(.{ .input_domains = &.{.{ .path = enclosing, .domain_index = 1 }} });
    try std.testing.expect(!ordinary.unknown);
    try std.testing.expectEqual(@as(usize, 1), ordinary.inputs.items.len);
    try std.testing.expect(ordinary.inputs.items[0].target.eql(.{ .input_index = 0, .projections = enclosing.projections, .storage_domain = 1 }));
    for (0..2) |index| {
        var nested = Infer.AccessEffects.init(a);
        inference.access_sink = &nested;
        var source = enclosing;
        source.storage_domain = @intCast(index);
        try inference.recordRegionLocatingReads(.{
            .input_generation_dependencies = &.{enclosing},
            .input_domains = &.{.{ .path = source, .domain_index = 1 }},
        });
        try std.testing.expect(nested.unknown);
        // Keep the independent locating read, but never publish the second
        // domain as if it had been selected directly from the receiver.
        try std.testing.expectEqual(@as(usize, 1), nested.inputs.items.len);
        try std.testing.expect(nested.inputs.items[0].target.eql(enclosing));
    }
}

test "forwarded reference evidence is conservative across alternatives and receiver erasure" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var graph: graph_mod.GlobalSemanticGraph = .{};
    defer graph.deinit(a);
    var engine = summaries.Engine.init(a);
    defer engine.deinit();
    var infer = Infer.init(a, &graph, &engine);
    defer infer.deinit();
    const first = facts.ValueEffect{ .reference_relation = .{ .source = .{ .input_index = 0 } } };
    const second = facts.ValueEffect{ .reference_relation = .{ .source = .{ .input_index = 1 } } };
    try std.testing.expect(Infer.requiresOutputSubstitution(first));
    try std.testing.expect(!summaries.valueEffectEql(first, second));
    try std.testing.expect(!summaries.valueEffectEql(first, .{}));
    try std.testing.expect(!summaries.valueEffectEql(.{}, first));
    try std.testing.expect((try infer.joinStorageAlternatives(null, first, first)).reference_relation != null);
    for ([_]facts.ValueEffect{ try infer.joinStorageAlternatives(null, first, .{}), try infer.joinStorageAlternatives(null, .{}, first), try infer.joinStorageAlternatives(null, first, second), try infer.joinStorageAlternatives(null, second, first) }) |joined| {
        try std.testing.expectEqual(@as(?facts.ReferenceRelation, null), joined.reference_relation);
    }
    try std.testing.expectEqual(@as(?facts.ReferenceRelation, null), (try infer.projectValueEffect(first, .{ .field = 0 })).reference_relation);
    try std.testing.expectEqual(@as(?facts.ReferenceRelation, null), (try infer.bindVirtualReceiverValues(first, 0)).reference_relation);
    const forwarded = try infer.bindVirtualReceiverValues(second, 0);
    try std.testing.expectEqual(@as(u32, 1), forwarded.reference_relation.?.source.input_index);
}

test "unknown choice alternatives cannot preserve another branch's reference proof" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var graph: graph_mod.GlobalSemanticGraph = .{};
    defer graph.deinit(a);
    var engine = summaries.Engine.init(a);
    defer engine.deinit();
    var infer = Infer.init(a, &graph, &engine);
    defer infer.deinit();
    const reference = facts.ValueEffect{ .reference_relation = .{ .source = .{ .input_index = 0 } } };
    const known = facts.ValueEffect{
        .known_choice_variant = 0,
        .variants = &.{.{ .index = 0, .value = &reference }},
    };
    for ([_]facts.ValueEffect{ .{}, .{ .known_choice_variant = 0 } }) |unknown| {
        const joined = try infer.joinStorageAlternatives(null, known, unknown);
        try std.testing.expect(joined.variants[0].value.reference_relation == null);
        try std.testing.expectEqual(unknown.known_choice_variant, joined.known_choice_variant);
        const reverse = try infer.joinStorageAlternatives(null, unknown, known);
        try std.testing.expect(reverse.variants[0].value.reference_relation == null);
        try std.testing.expectEqual(unknown.known_choice_variant, reverse.known_choice_variant);
    }
    // A branch known to return another case cannot supply this payload.
    const other_case = facts.ValueEffect{ .known_choice_variant = 1 };
    const joined = try infer.joinStorageAlternatives(null, known, other_case);
    try std.testing.expect(joined.variants[0].value.reference_relation != null);
    try std.testing.expect(joined.known_choice_variant == null);
}

test "typed alternative joins distinguish a scalar value origin from native address evidence" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var graph: graph_mod.GlobalSemanticGraph = .{};
    defer graph.deinit(a);
    try graph.types.appendSlice(a, &.{ .{ .builtin = .Int32 }, .{ .builtin = .UIntNative } });
    var engine = summaries.Engine.init(a);
    defer engine.deinit();
    var infer = Infer.init(a, &graph, &engine);
    defer infer.deinit();
    const origin: facts.ValueEffect = .{ .input_place_values = &.{.{ .input_index = 0 }} };
    const scalar = try infer.joinStorageAlternatives(@enumFromInt(0), origin, .{});
    try std.testing.expect(!scalar.storage_capability_incomplete);
    try std.testing.expect(!scalar.reference_target_incomplete);
    try std.testing.expectEqual(@as(usize, 1), scalar.input_place_values.len);
    const address = try infer.joinStorageAlternatives(@enumFromInt(1), origin, .{});
    try std.testing.expect(address.storage_capability_incomplete);
    const erased = try infer.joinStorageAlternatives(null, origin, .{});
    try std.testing.expect(erased.storage_capability_incomplete);
    try std.testing.expect(erased.reference_target_incomplete);
}

test "unknown choice alternatives cannot grant storage authorization" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var graph: graph_mod.GlobalSemanticGraph = .{};
    defer graph.deinit(a);
    var engine = summaries.Engine.init(a);
    defer engine.deinit();
    var infer = Infer.init(a, &graph, &engine);
    defer infer.deinit();
    const permission = facts.ValueEffect{ .input_storage_capabilities = &.{.{ .input_index = 0 }} };
    const known = facts.ValueEffect{
        .known_choice_variant = 0,
        .variants = &.{.{ .index = 0, .value = &permission }},
    };
    for ([_]facts.ValueEffect{ .{}, .{ .known_choice_variant = 0 } }) |unknown| {
        const joined = try infer.joinStorageAlternatives(null, known, unknown);
        const payload = joined.variants[0].value;
        try std.testing.expect(payload.storage_capability_incomplete);
        // Keep the possible identity for consumption/alias checking.
        try std.testing.expectEqual(@as(usize, 1), payload.input_storage_capabilities.len);
        const reverse = try infer.joinStorageAlternatives(null, unknown, known);
        try std.testing.expect(reverse.variants[0].value.storage_capability_incomplete);
    }
    const other_case = facts.ValueEffect{ .known_choice_variant = 1 };
    const joined = try infer.joinStorageAlternatives(null, known, other_case);
    try std.testing.expect(!joined.variants[0].value.storage_capability_incomplete);

    // A symbolic input is conditional evidence: require its selected payload,
    // rather than declaring it absent or borrowing another branch's permission.
    const input = facts.ValueEffect{ .input_dependencies = &.{.{ .path = .{ .input_index = 1 } }} };
    const from_input = try infer.joinStorageAlternatives(null, known, input);
    const payload = from_input.variants[0].value;
    try std.testing.expect(!payload.storage_capability_incomplete);
    var requires_payload = false;
    for (payload.input_storage_authorizations) |path| {
        if (path.input_index == 1 and path.projections.len == 1 and path.projections[0] == .variant and path.projections[0].variant == 0)
            requires_payload = true;
    }
    try std.testing.expect(requires_payload);
}

test "alternative joins retain canonical symbolic array element paths" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var graph: graph_mod.GlobalSemanticGraph = .{};
    defer graph.deinit(a);
    try graph.types.appendSlice(a, &.{
        .{ .builtin = .UIntNative },
        .{ .array = .{ .element = @enumFromInt(0), .length = 1 } },
    });
    var engine = summaries.Engine.init(a);
    defer engine.deinit();
    var infer = Infer.init(a, &graph, &engine);
    defer infer.deinit();
    const permission = facts.ValueEffect{ .input_storage_capabilities = &.{.{ .input_index = 0 }} };
    const known = facts.ValueEffect{ .fields = &.{.{ .index = 0, .value = &permission }} };
    const input = facts.ValueEffect{ .input_dependencies = &.{.{ .path = .{ .input_index = 1 } }} };
    const joined = try infer.joinStorageAlternatives(@enumFromInt(1), known, input);
    const reverse = try infer.joinStorageAlternatives(@enumFromInt(1), input, known);
    for ([_]facts.ValueEffect{ joined, reverse }) |alternative| {
        const element = alternative.fields[0].value;
        try std.testing.expect(!element.storage_capability_incomplete);
        var requires_element = false;
        for (element.input_storage_authorizations) |path| if (path.input_index == 1) {
            try std.testing.expectEqual(@as(usize, 1), path.projections.len);
            try std.testing.expect(path.projections[0] == .static_index);
            try std.testing.expectEqual(@as(usize, 0), path.projections[0].static_index);
            requires_element = true;
        };
        try std.testing.expect(requires_element);
    }
}

test "dynamic element selection cannot grant another element's acquisition permission" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var graph: graph_mod.GlobalSemanticGraph = .{};
    defer graph.deinit(a);
    var engine = summaries.Engine.init(a);
    defer engine.deinit();
    var infer = Infer.init(a, &graph, &engine);
    defer infer.deinit();
    const permission = facts.ValueEffect{ .input_storage_capabilities = &.{.{ .input_index = 0 }} };
    const unknown: facts.ValueEffect = .{};
    const array = facts.ValueEffect{ .fields = &.{
        .{ .index = 0, .value = &permission },
        .{ .index = 1, .value = &unknown },
    } };
    const selected = try infer.projectValueEffect(array, .dynamic_index);
    try std.testing.expect(selected.storage_capability_incomplete);
    try std.testing.expectEqual(@as(usize, 1), selected.input_storage_capabilities.len);
    const exact = try infer.projectValueEffect(array, .{ .static_index = 0 });
    try std.testing.expect(!exact.storage_capability_incomplete);
}

test "audited reference views preserve backing without claiming containment" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var graph: graph_mod.GlobalSemanticGraph = .{};
    defer graph.deinit(a);
    try graph.types.appendSlice(a, &.{
        .{ .builtin = .Int32 },
        .{ .pointer = .{ .child = @enumFromInt(0), .mutability = .read_only } },
        .{ .builtin = .UIntNative },
    });
    for ([_]graph_mod.GlobalTypeId{ @enumFromInt(1), @enumFromInt(2), @enumFromInt(1) }) |ty|
        try graph.fields.append(a, .{ .name = .{ .start = 0, .len = 0 }, .source = .{ .file_index = 0, .offset = 0 }, .ty = ty });
    const function: graph_mod.Function = .{
        .declaration = @enumFromInt(0),
        .input = .{ .start = 0, .len = 2 },
        .output = .{ .start = 2, .len = 1 },
        .safety_primitive = .reference_offset,
    };
    try graph.functions.append(a, function);
    var engine = summaries.Engine.init(a);
    defer engine.deinit();
    var infer = Infer.init(a, &graph, &engine);
    defer infer.deinit();
    try std.testing.expectEqual(.backing, infer.primitiveReferenceRelation(function).?.grade);
    var view = function;
    view.safety_primitive = .reinterpret_reference;
    view.input.len = 1;
    graph.fields.items[2].ty = @enumFromInt(3);
    try graph.types.append(a, .{ .pointer = .{ .child = @enumFromInt(2), .mutability = .read_only } });
    graph.functions.items[0] = view;
    const relation = infer.primitiveReferenceRelation(view).?;
    try std.testing.expectEqual(.backing, relation.grade);
    try std.testing.expect(relation.source.eql(.{ .input_index = 0 }));
    const effect = try infer.primitiveValueEffect(.reinterpret_reference, 0, @enumFromInt(0));
    try std.testing.expect(effect.reference_relation.?.eql(relation));
    try std.testing.expectEqual(@as(usize, 1), effect.input_dependencies.len);
    try std.testing.expect(effect.input_dependencies[0].validity_only);
    try std.testing.expectEqual(@as(usize, 0), effect.input_places.len);
    try std.testing.expectEqual(@as(usize, 0), effect.input_place_values.len);
    try std.testing.expectEqual(@as(usize, 0), effect.input_storage_capabilities.len);
    for ([_]primitives.BuiltinType{ .Void, .Any }) |builtin| {
        const child: graph_mod.GlobalTypeId = @enumFromInt(graph.types.items.len);
        try graph.types.append(a, .{ .builtin = builtin });
        const pointer: graph_mod.GlobalTypeId = @enumFromInt(graph.types.items.len);
        try graph.types.append(a, .{ .pointer = .{ .child = child, .mutability = .read_only } });
        graph.fields.items[0].ty = pointer;
        try std.testing.expect(infer.primitiveReferenceRelation(view) == null);
    }
    var unrelated = function;
    unrelated.safety_primitive = .none;
    try std.testing.expect(infer.primitiveReferenceRelation(unrelated) == null);
}

test "alias target alternatives cannot borrow another target's universal reference relation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var graph: graph_mod.GlobalSemanticGraph = .{};
    defer graph.deinit(a);
    const source: primitives.SourceRef = .{ .file_index = 0, .offset = 0 };
    try graph.types.appendSlice(a, &.{
        .{ .builtin = .Int32 },
        .{ .pointer = .{ .child = @enumFromInt(0), .mutability = .read_only } },
        .{ .structural = .{ .fields = .{ .start = 0, .len = 1 } } },
        .{ .pointer = .{ .child = @enumFromInt(2), .mutability = .read_only } },
    });
    try graph.fields.append(a, .{ .name = .{ .start = 0, .len = 0 }, .source = source, .ty = @enumFromInt(1) });
    try graph.functions.append(a, .{ .declaration = @enumFromInt(0), .input = .{ .start = 0, .len = 0 }, .output = .{ .start = 0, .len = 0 } });
    for (0..3) |index| {
        const ty: graph_mod.GlobalTypeId = @enumFromInt(if (index < 2) @as(u32, 2) else 3);
        try graph.bindings.append(a, .{ .name = .{ .start = 0, .len = 0 }, .source = source, .ty = ty, .mutability = .constant });
        try graph.nodes.append(a, .{ .source = source, .ty = ty, .content = .{ .binding_use = @enumFromInt(index) } });
    }
    var engine = summaries.Engine.init(a);
    defer engine.deinit();
    var infer = Infer.init(a, &graph, &engine);
    defer infer.deinit();
    var flow = Infer.CapabilityFlow.init(a);
    defer flow.deinit();
    const reference: facts.ValueEffect = .{ .reference_relation = .{ .source = .{ .input_index = 0 } } };
    const known: facts.ValueEffect = .{ .fields = &.{.{ .index = 0, .value = &reference }} };
    try flow.bindings.put(@enumFromInt(0), &known);
    try flow.bindings.put(@enumFromInt(1), &facts.empty_value_effect);
    try flow.addresses.put(@enumFromInt(2), &.{ @enumFromInt(0), @enumFromInt(1) });
    try graph.nodes.append(a, .{ .source = source, .ty = @enumFromInt(2), .content = .{ .dereference = .{
        .pointer = @enumFromInt(2),
        .ty = @enumFromInt(2),
        .pointer_type = @enumFromInt(3),
    } } });
    for ([_]graph_mod.GlobalNodeId{ @enumFromInt(2), @enumFromInt(3) }) |node| {
        for (0..2) |unknown_index| {
            try flow.bindings.put(@enumFromInt(0), if (unknown_index == 0) &facts.empty_value_effect else &known);
            try flow.bindings.put(@enumFromInt(1), if (unknown_index == 1) &facts.empty_value_effect else &known);
            const merged = try infer.capability_value(@enumFromInt(0), node, &flow);
            const field = try infer.projectValueEffect(merged, .{ .field = 0 });
            try std.testing.expect(field.reference_relation == null);
        }
        try flow.bindings.put(@enumFromInt(0), &known);
        try flow.bindings.put(@enumFromInt(1), &known);
        const common = try infer.projectValueEffect(try infer.capability_value(@enumFromInt(0), node, &flow), .{ .field = 0 });
        try std.testing.expect(common.reference_relation.?.eql(reference.reference_relation.?));
        try flow.addresses.put(@enumFromInt(2), &.{@enumFromInt(0)});
        const single = try infer.projectValueEffect(try infer.capability_value(@enumFromInt(0), node, &flow), .{ .field = 0 });
        try std.testing.expect(single.reference_relation.?.eql(reference.reference_relation.?));
        try flow.addresses.put(@enumFromInt(2), &.{ @enumFromInt(0), @enumFromInt(1) });
    }

    try infer.bindings.put(@enumFromInt(0), &known);
    try infer.bindings.put(@enumFromInt(1), &facts.empty_value_effect);
    try infer.local_address_bindings.put(@enumFromInt(2), &.{@enumFromInt(0)});
    const single = (try infer.localPointeeEffect(@enumFromInt(0), @enumFromInt(2))).?;
    const retained = try infer.projectValueEffect(single, .{ .field = 0 });
    try std.testing.expect(retained.reference_relation.?.eql(reference.reference_relation.?));
    try infer.local_address_bindings.put(@enumFromInt(2), &.{ @enumFromInt(0), @enumFromInt(1) });
    const alternatives = (try infer.localPointeeEffect(@enumFromInt(0), @enumFromInt(2))).?;
    try std.testing.expect((try infer.projectValueEffect(alternatives, .{ .field = 0 })).reference_relation == null);
}

test "reference alternative join retains only the common weaker guarantee" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var graph: graph_mod.GlobalSemanticGraph = .{};
    defer graph.deinit(a);
    var engine = summaries.Engine.init(a);
    defer engine.deinit();
    var infer = Infer.init(a, &graph, &engine);
    defer infer.deinit();
    const Grade = @FieldType(facts.ReferenceRelation, "grade");
    for (std.meta.tags(Grade)) |first| for (std.meta.tags(Grade)) |second| {
        const left: facts.ValueEffect = .{ .reference_relation = .{ .source = .{ .input_index = 0 }, .grade = first } };
        const right: facts.ValueEffect = .{ .reference_relation = .{ .source = .{ .input_index = 0 }, .grade = second } };
        const joined = try infer.joinStorageAlternatives(null, left, right);
        const expected: Grade = @enumFromInt(@max(@intFromEnum(first), @intFromEnum(second)));
        try std.testing.expect(joined.reference_relation != null);
        try std.testing.expectEqual(expected, joined.reference_relation.?.grade);
        try std.testing.expect((try infer.joinStorageAlternatives(null, left, .{})).reference_relation == null);
        try std.testing.expect((try infer.joinStorageAlternatives(null, .{}, right)).reference_relation == null);
        var other = right;
        other.reference_relation.?.source.input_index = 1;
        try std.testing.expect((try infer.joinStorageAlternatives(null, left, other)).reference_relation == null);
    };
}

test "reference substitution preserves only direct immutable input observations" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var graph: graph_mod.GlobalSemanticGraph = .{};
    defer graph.deinit(a);
    const source: primitives.SourceRef = .{ .file_index = 0, .offset = 0 };
    try graph.types.appendSlice(a, &.{ .{ .builtin = .Int32 }, .{ .pointer = .{ .child = @enumFromInt(0), .mutability = .read_only } } });
    for (0..2) |_| try graph.bindings.append(a, .{ .name = .{ .start = 0, .len = 0 }, .source = source, .ty = @enumFromInt(1), .mutability = .constant });
    try graph.binding_refs.append(a, @enumFromInt(0));
    try graph.functions.append(a, .{ .declaration = @enumFromInt(0), .input = .{ .start = 0, .len = 0 }, .output = .{ .start = 0, .len = 0 }, .input_bindings = .{ .start = 0, .len = 1 } });
    try graph.nodes.append(a, .{ .source = source, .ty = @enumFromInt(1), .content = .{ .binding_use = @enumFromInt(0) } });
    var engine = summaries.Engine.init(a);
    defer engine.deinit();
    var infer = Infer.init(a, &graph, &engine);
    defer infer.deinit();
    const arguments = [_]graph_mod.ValueField{.{ .name = .{ .start = 0, .len = 0 }, .value = @enumFromInt(0) }};
    const recipe: facts.ValueEffect = .{ .reference_relation = .{ .source = .{ .input_index = 0 }, .grade = .backing } };
    const result = try infer.substituteOutput(@enumFromInt(0), recipe, &arguments);
    try std.testing.expect(result.reference_relation.?.eql(recipe.reference_relation.?));
    const payload: facts.ValueEffect = .{ .variants = &.{.{ .index = 0, .value = &recipe }} };
    const wrapped = try infer.substituteOutput(@enumFromInt(0), payload, &arguments);
    try std.testing.expect(wrapped.variants[0].value.reference_relation.?.eql(recipe.reference_relation.?));
    const replaced = try infer.substituteOutputWithOverride(@enumFromInt(0), recipe, &arguments, .{ .input_index = 0, .effect = .{} });
    try std.testing.expect(replaced.reference_relation == null);
    var projected = recipe;
    projected.reference_relation.?.source.projections = &.{.{ .field = 0 }};
    try std.testing.expect(infer.directInputReferenceRelation(@enumFromInt(0), projected.reference_relation.?, &arguments, null) == null);
    graph.bindings.items[0].mutability = .variable;
    try std.testing.expect((try infer.substituteOutput(@enumFromInt(0), recipe, &arguments)).reference_relation == null);
    graph.bindings.items[0].mutability = .constant;
    graph.nodes.items[0].content = .{ .binding_use = @enumFromInt(1) };
    try std.testing.expect((try infer.substituteOutput(@enumFromInt(0), recipe, &arguments)).reference_relation == null);
}

test "nominal choices retain reference-bearing payload classification" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var graph: graph_mod.GlobalSemanticGraph = .{};
    defer graph.deinit(a);
    const source: primitives.SourceRef = .{ .file_index = 0, .offset = 0 };
    try graph.types.appendSlice(a, &.{
        .{ .builtin = .Int32 },
        .{ .pointer = .{ .child = @enumFromInt(0), .mutability = .read_only } },
        .{ .nominal = @enumFromInt(0) },
        .{ .nominal = @enumFromInt(1) },
    });
    try graph.variants.appendSlice(a, &.{
        .{ .name = .{ .start = 0, .len = 0 }, .payload_type = @enumFromInt(1), .source = source, .value = 0 },
        .{ .name = .{ .start = 0, .len = 0 }, .payload_type = @enumFromInt(0), .source = source, .value = 1 },
    });
    try graph.type_definitions.appendSlice(a, &.{
        .{ .source = source, .choice_variants = .{ .start = 0, .len = 1 } },
        .{ .source = source, .choice_variants = .{ .start = 1, .len = 1 } },
    });
    var engine = summaries.Engine.init(a);
    defer engine.deinit();
    var infer = Infer.init(a, &graph, &engine);
    defer infer.deinit();
    try std.testing.expect(infer.typeContainsPointer(@enumFromInt(2)));
    try std.testing.expect(!infer.typeContainsPointer(@enumFromInt(3)));
}

test "input snapshot observations stop at reference leaves" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var graph: graph_mod.GlobalSemanticGraph = .{};
    defer graph.deinit(a);
    const source: primitives.SourceRef = .{ .file_index = 0, .offset = 0 };
    try graph.types.appendSlice(a, &.{
        .{ .builtin = .Int32 },
        .{ .pointer = .{ .child = @enumFromInt(0), .mutability = .read_only } },
        .{ .nominal = @enumFromInt(0) },
        .{ .pointer = .{ .child = @enumFromInt(2), .mutability = .read_only } },
    });
    try graph.variants.append(a, .{ .name = .{ .start = 0, .len = 0 }, .payload_type = @enumFromInt(1), .source = source, .value = 0 });
    try graph.type_definitions.append(a, .{ .source = source, .choice_variants = .{ .start = 0, .len = 1 } });
    var engine = summaries.Engine.init(a);
    defer engine.deinit();
    var infer = Infer.init(a, &graph, &engine);
    defer infer.deinit();
    const observed = try infer.inputReferenceObservations(.{}, @enumFromInt(2), .{ .input_index = 0 }, 0);
    const leaf = try infer.projectValueEffect(observed, .{ .variant = 0 });
    try std.testing.expect(leaf.reference_relation.?.source.eql(.{ .input_index = 0, .projections = &.{.{ .variant = 0 }} }));
    const pointer = try infer.inputReferenceObservations(.{}, @enumFromInt(3), .{ .input_index = 1 }, 0);
    try std.testing.expect(pointer.reference_relation.?.source.eql(.{ .input_index = 1 }));
    try std.testing.expectEqual(@as(usize, 0), pointer.variants.len);
    try std.testing.expectEqual(@as(usize, 0), pointer.fields.len);
    try std.testing.expectEqual(@as(usize, 0), pointer.fresh_storage_capabilities.len);
    try std.testing.expectEqual(@as(usize, 0), pointer.fresh_owned_roots.len);
}

test "body reference alternatives weaken published identities without creating resources" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var graph: graph_mod.GlobalSemanticGraph = .{};
    defer graph.deinit(a);
    var engine = summaries.Engine.init(a);
    defer engine.deinit();
    var infer = Infer.init(a, &graph, &engine);
    defer infer.deinit();
    var original = try infer.inputValueEffect(0, &.{});
    original.reference_relation = .{ .source = .{ .input_index = 0 }, .grade = .identity };
    const branch: facts.SafetySummary = .{ .outputs = &.{original} };
    const initial: facts.SafetySummary = .{
        .outputs = &.{original},
        .guarded_effects = &.{.{ .conditions = .{}, .effects = &branch }},
    };
    const alternatives = &[_]Infer.BodyOutputAlternative{.{ .output_index = 0, .source = .{ .input_index = 1, .projections = &.{.{ .field = 0 }} } }};
    const widened = try infer.withBodyOutputAlternatives(initial, alternatives);
    try std.testing.expect(widened.outputs[0].reference_relation == null);
    try std.testing.expectEqual(@as(usize, 2), widened.outputs[0].input_dependencies.len);
    for (widened.outputs[0].input_dependencies) |dependency| try std.testing.expect(!dependency.transfers_ownership);
    try std.testing.expectEqual(@as(usize, 0), widened.outputs[0].fresh_owned_roots.len);
    try std.testing.expectEqual(@as(usize, 0), widened.outputs[0].fresh_storage_capabilities.len);
    try std.testing.expectEqual(@as(usize, 0), widened.outputs[0].fresh_executions.len);
    try std.testing.expectEqual(@as(usize, 0), widened.completed_executions.len);
    try std.testing.expect(widened.guarded_effects[0].effects.outputs[0].reference_relation == null);
    try std.testing.expectEqual(@as(usize, 2), widened.guarded_effects[0].effects.outputs[0].input_dependencies.len);
    try std.testing.expect(initial.outputs[0].reference_relation != null);
    const repeated = try infer.withBodyOutputAlternatives(widened, alternatives);
    try std.testing.expect(summaries.valueEffectEql(widened.outputs[0], repeated.outputs[0]));
}

test "body reference alternative collection only dirties a function for new sources" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var engine = summaries.Engine.init(a);
    defer engine.deinit();
    var infer = Infer.init(a, undefined, &engine);
    defer infer.deinit();
    const alternative: Infer.BodyOutputAlternative = .{ .output_index = 0, .source = .{ .input_index = 1, .projections = &.{.{ .field = 0 }} } };
    try std.testing.expect(try infer.addBodyOutputAlternatives(@enumFromInt(0), &.{alternative}));
    try std.testing.expect(!try infer.addBodyOutputAlternatives(@enumFromInt(0), &.{alternative}));
    try std.testing.expectEqual(@as(usize, 1), infer.body_output_alternatives.get(@enumFromInt(0)).?.len);
}

fn hasReferenceTargetRecipe(effect: facts.ValueEffect) bool {
    if (effect.static_reference != null or effect.input_places.len != 0 or effect.input_place_values.len != 0) return true;
    for (effect.input_dependencies) |dependency| if (!dependency.validity_only) return true;
    return if (effect.reference_relation) |relation| relation.grade == .identity else false;
}

test "address snapshot recipe is lost when an alternative changes the value" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var engine = summaries.Engine.init(a);
    defer engine.deinit();
    var infer = Infer.init(a, undefined, &engine);
    defer infer.deinit();
    const path: facts.InputPath = .{ .input_index = 0 };
    const copied: facts.ValueEffect = .{
        .input_backing_observation = path,
        .input_dependencies = &.{.{ .path = path, .validity_only = true }},
    };
    var changed = copied;
    changed.input_backing_observation = null;
    try std.testing.expect((try infer.joinStorageAlternatives(null, copied, changed)).input_backing_observation == null);
    try std.testing.expect((try infer.joinStorageAlternatives(null, copied, copied)).input_backing_observation.?.eql(path));
}

test "static reference joins preserve unresolved alternatives" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var graph: graph_mod.GlobalSemanticGraph = .{};
    defer graph.deinit(a);
    var engine = summaries.Engine.init(a);
    defer engine.deinit();
    var infer = Infer.init(a, &graph, &engine);
    defer infer.deinit();

    const observed: facts.ValueEffect = .{ .static_reference = 1 };
    const forwarded: facts.ValueEffect = .{ .input_dependencies = &.{.{ .path = .{ .input_index = 0 } }} };
    const unknown = try infer.joinStorageAlternatives(null, forwarded, .{});
    const joined = try infer.joinStorageAlternatives(null, observed, unknown);
    try std.testing.expect(joined.static_reference == null);
    try std.testing.expect(joined.reference_target_incomplete);
    try std.testing.expect((try infer.joinStorageAlternatives(null, observed, .{})).reference_target_incomplete);
    const either = try infer.joinStorageAlternatives(null, observed, forwarded);
    try std.testing.expect(either.static_reference == null);
    try std.testing.expect(either.reference_target_incomplete);
    try std.testing.expectEqual(@as(usize, 1), either.input_dependencies.len);
    const distinct = try infer.joinStorageAlternatives(null, observed, .{ .static_reference = 2 });
    try std.testing.expect(distinct.static_reference == null);
    try std.testing.expect(distinct.reference_target_incomplete);
}

test "reference alternative joins preserve uncertainty and do not add requirements to identical values" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var graph: graph_mod.GlobalSemanticGraph = .{};
    defer graph.deinit(a);
    var engine = summaries.Engine.init(a);
    defer engine.deinit();
    var infer = Infer.init(a, &graph, &engine);
    defer infer.deinit();
    const known: facts.ValueEffect = .{
        .reference_relation = .{ .source = .{ .input_index = 0 }, .grade = .identity },
        .input_dependencies = &.{.{ .path = .{ .input_index = 0 } }},
    };
    const same = try infer.joinStorageAlternatives(null, known, known);
    try std.testing.expect(summaries.valueEffectEql(known, same));
    try std.testing.expectEqual(@as(usize, 0), same.input_storage_authorizations.len);
    for ([_][2]facts.ValueEffect{ .{ known, .{} }, .{ .{}, known } }) |alternatives| {
        const joined = try infer.joinStorageAlternatives(null, alternatives[0], alternatives[1]);
        try std.testing.expect(joined.reference_target_incomplete);
        try std.testing.expect(joined.reference_relation == null);
        const repeated = try infer.mergeValueEffects(joined, known);
        try std.testing.expect(repeated.reference_target_incomplete);
        try std.testing.expect(!summaries.valueEffectEql(known, joined));
    }
}

test "observed stores share summary payloads and survive publication without local identities" {
    const observed = @import("observed_store.zig");
    const Stores = observed.Stores(facts.InputRoute, facts.ValueEffect);
    const Context = struct {
        infer: *Infer,
        pub fn relation(_: @This(), a: facts.InputRoute, b: facts.InputRoute) observed.Relation {
            if (a.eql(b)) return .same;
            return .unknown;
        }
        pub fn join(self: @This(), a: facts.ValueEffect, b: facts.ValueEffect) !facts.ValueEffect {
            return self.infer.joinStorageAlternatives(null, a, b);
        }
        pub fn equal(_: @This(), a: facts.ValueEffect, b: facts.ValueEffect) bool {
            return summaries.valueEffectEql(a, b);
        }
    };
    var publication = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer publication.deinit();
    const a = publication.allocator();
    var graph: graph_mod.GlobalSemanticGraph = .{};
    defer graph.deinit(a);
    var engine = summaries.Engine.init(a);
    defer engine.deinit();
    var infer = Infer.init(a, &graph, &engine);
    defer infer.deinit();
    var snapshot: []const Stores.Definition = undefined;
    {
        var transient = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer transient.deinit();
        const temporary = transient.allocator();
        var source = Stores.init(temporary, std.testing.allocator);
        defer source.deinit();
        const selectors = try temporary.dupe(facts.StorageSelector, &.{.{ .projection = .{ .field = 0 } }});
        const first: facts.InputRoute = .{ .input_index = 0, .selectors = selectors };
        const other: facts.InputRoute = .{ .input_index = 1, .selectors = selectors };
        var source_engine = summaries.Engine.init(temporary);
        defer source_engine.deinit();
        var source_infer = Infer.init(temporary, &graph, &source_engine);
        defer source_infer.deinit();
        const context = Context{ .infer = &source_infer };
        try source.store(other, .{ .input_dependencies = try temporary.dupe(facts.InputDependency, &.{.{ .path = .{ .input_index = 2 } }}) }, true, context);
        try source.store(first, .{ .input_dependencies = try temporary.dupe(facts.InputDependency, &.{.{ .path = .{ .input_index = 3 } }}) }, true, context);
        var copy = @import("fact_snapshot.zig").Copy{ .allocator = a, .scratch = std.testing.allocator };
        defer copy.deinit();
        snapshot = try copy.value([]const Stores.Definition, try source.snapshot(temporary));
    }
    var restored = try Stores.restore(a, std.testing.allocator, snapshot);
    defer restored.deinit();
    const context = Context{ .infer = &infer };
    const selectors = [_]facts.StorageSelector{.{ .projection = .{ .field = 0 } }};
    const first: facts.InputRoute = .{ .input_index = 0, .selectors = &selectors };
    const other: facts.InputRoute = .{ .input_index = 1, .selectors = &selectors };
    const initial: facts.ValueEffect = .{ .input_dependencies = &.{.{ .path = .{ .input_index = 4 } }} };
    const replaced = try restored.read(first, initial, context);
    try std.testing.expect(summaries.valueEffectEql(replaced, .{ .input_dependencies = &.{.{ .path = .{ .input_index = 3 } }} }));
    const unresolved = try restored.read(other, initial, context);
    try std.testing.expectEqual(@as(usize, 2), unresolved.input_dependencies.len);
    try std.testing.expectEqual(@as(u32, 2), unresolved.input_dependencies[0].path.input_index);
    try std.testing.expectEqual(@as(u32, 3), unresolved.input_dependencies[1].path.input_index);
    try std.testing.expectEqual(@as(usize, 0), unresolved.fresh_owned_roots.len);
    try std.testing.expectEqual(@as(usize, 0), unresolved.fresh_storage_capabilities.len);
    try std.testing.expectEqual(@as(usize, 0), unresolved.fresh_executions.len);
}

pub fn executionResult(graph: *const graph_mod.GlobalSemanticGraph, worker: graph_mod.GlobalFunctionId, summary: facts.SafetySummary) facts.ExecutionResult {
    if (summary.exact_moved_input) |index| return .{ .forwarded_input = index };
    if (updatedExecutionOutput(graph, worker, summary)) |output| return .{ .updated_input = output };
    return .unavailable;
}

fn updatedExecutionOutput(graph: *const graph_mod.GlobalSemanticGraph, worker: graph_mod.GlobalFunctionId, summary: facts.SafetySummary) ?*const facts.ValueEffect {
    if (summary.outputs.len != 1 or summary.unknown_access or summary.unresolved_transfer) return null;
    if (summary.opaque_storage_effects.len != 0 or summary.opaque_relocation_sources.len != 0 or summary.opaque_storage_empties.len != 0 or
        summary.invalidated_domains.len != 0 or summary.storage_capability_uses.len != 0) return null;
    const output = &summary.outputs[0];
    if (!output.fields_are_updates) return null;
    const base = Infer.projectedUpdateBase(output.*) orelse return null;
    const function = graph.function(worker);
    if (function.output.len != 1 or base.input_index >= function.input.len or base.storage_domain != null or base.projections.len != 0) return null;
    const input_type = graph.fields.items[function.input.start + base.input_index].ty;
    const output_type = graph.fields.items[function.output.start].ty;
    if (!types.equal(graph, input_type, output_type)) return null;
    // The input transfer proves all untouched slots. Updated slots must
    // establish their guarantees independently of the submitted value.
    if (!isPortableSnapshotUpdate(graph, output_type, output.*, base, true)) return null;
    return output;
}

fn isPortableSnapshotUpdate(graph: *const graph_mod.GlobalSemanticGraph, ty: graph_mod.GlobalTypeId, effect: facts.ValueEffect, position: facts.InputPath, outer: bool) bool {
    var metadata = effect;
    metadata.fields = &.{};
    metadata.fields_are_updates = false;
    metadata.fresh_cleanup_obligation = false;

    // A validity-only read of the same slot can retain an existing
    // dependency but cannot introduce a dependency on another argument.
    for (effect.input_dependencies) |dependency| if (!dependency.path.eql(position)) return false;
    for (effect.input_execution_receipts) |path| if (!path.eql(position)) return false;
    for (effect.input_place_values) |path| if (!path.eql(position)) return false;
    if (effect.input_backing_observation) |path| if (!path.eql(position)) return false;
    if (effect.virtual_receiver_input) |path| if (!path.eql(position)) return false;
    metadata.input_dependencies = &.{};
    metadata.input_execution_receipts = &.{};
    metadata.input_place_values = &.{};
    metadata.input_backing_observation = null;
    metadata.virtual_receiver_input = null;
    for (effect.input_storage_capabilities) |path| if (!path.eql(position)) return false;
    metadata.input_storage_capabilities = &.{};
    if (!facts.isEmptyValue(metadata)) return false;
    if (!outer and !@import("transfer_evidence.zig").proves(graph, ty, .{})) return false;
    if (effect.fields.len == 0) return true;
    const layout = types.fields(graph, ty) orelse return false;
    var buffer: [64]facts.Projection = undefined;
    if (position.projections.len >= buffer.len) return false;
    @memcpy(buffer[0..position.projections.len], position.projections);
    const projections = buffer[0 .. position.projections.len + 1];
    for (effect.fields) |field| {
        if (field.index >= layout.len) return false;
        projections[position.projections.len] = .{ .field = field.index };
        const child_type = graph.fields.items[layout.start + field.index].ty;
        if (!isPortableSnapshotUpdate(graph, child_type, field.value.*, .{
            .input_index = position.input_index,
            .projections = projections,
        }, false)) return false;
    }
    return true;
}

pub fn executionTransferWorker(graph: *const graph_mod.GlobalSemanticGraph, callee: graph_mod.GlobalFunctionId) ?graph_mod.GlobalFunctionId {
    for (graph.generic_function_instances.items) |instance| {
        if (instance.function != callee) continue;
        for (graph.generic_arguments.items[instance.arguments.start..][0..instance.arguments.len]) |argument| {
            if (argument.value != .definition or !std.mem.eql(u8, graph.text(argument.name), "F")) continue;
            const definition = argument.value.definition;
            const family = graph.familyDefinition(definition.origin);
            if (family.template_index != null or definition.captures.len != 0) return null;
            return graph.declaration(graph.familyDeclaration(definition.origin)).function_id;
        }
        break;
    }
    return null;
}

test "an excluded variant cannot select a staged execution result" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var graph: graph_mod.GlobalSemanticGraph = .{};
    defer graph.deinit(allocator);
    var engine = summaries.Engine.init(allocator);
    defer engine.deinit();
    var infer = Infer.init(allocator, &graph, &engine);
    defer infer.deinit();

    const selection: facts.TaskOutputSelection = .{ .receipt = .{ .input_index = 0 } };
    const effect: facts.ValueEffect = .{ .known_choice_variant = 0, .task_output = &selection };
    try std.testing.expect(facts.isEmptyValue(try infer.projectValueEffect(effect, .{ .variant = 1 })));
    const possible = try infer.projectValueEffect(effect, .{ .variant = 0 });
    try std.testing.expect(possible.task_output != null);

    const stale_payload: facts.ValueEffect = .{ .concurrent_receiver = true };
    const excluded: facts.ValueEffect = .{
        .known_choice_variant = 1,
        .variants = &.{.{ .index = 0, .value = &stale_payload }},
    };
    const joined = try infer.joinStorageAlternatives(null, excluded, effect);
    const selected = try infer.projectValueEffect(joined, .{ .variant = 0 });
    try std.testing.expect(!selected.concurrent_receiver);
    try std.testing.expect(selected.task_output != null);
}

test "a numeric backing write guarantee must hold for every write in the summary" {
    const path: facts.InputPath = .{ .input_index = 0 };
    var accesses = Infer.AccessEffects.init(std.testing.allocator);
    defer accesses.deinit();
    try accesses.addBackingInput(path, .read, true, false);
    try accesses.addBackingInput(path, .write, true, true);
    try accesses.addBackingInput(path, .read, true, false);
    try std.testing.expect(accesses.inputs.items[0].numeric_backing_write);
    try accesses.addBackingInput(path, .write, true, false);
    try accesses.addBackingInput(path, .write, true, true);
    try std.testing.expect(!accesses.inputs.items[0].numeric_backing_write);
}

test "task output summaries preserve extraction only for an unchanged value" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var graph: graph_mod.GlobalSemanticGraph = .{};
    var engine = summaries.Engine.init(allocator);
    defer engine.deinit();
    var infer = Infer.init(allocator, &graph, &engine);
    defer infer.deinit();
    const path: facts.InputPath = .{ .input_index = 0, .projections = &.{.dereference} };
    const value: facts.ValueEffect = .{ .task_output = &.{ .receipt = path } };
    const with_dependency: facts.ValueEffect = .{ .task_output = &.{ .receipt = path }, .explicit_dependency = true };
    const common = try infer.mergeValueEffects(value, value);
    try std.testing.expect(common.task_output.?.receipt.eql(path));
    try std.testing.expect((try infer.mergeValueEffects(value, with_dependency)).task_output.?.receipt.eql(path));
    try std.testing.expect((try infer.storeEffectProjection(value, &.{.{ .field = 0 }}, .{})).task_output == null);
    const other: facts.ValueEffect = .{ .task_output = &.{ .receipt = .{ .input_index = 1 } } };
    try std.testing.expect((try infer.mergeValueEffects(value, other)).task_output == null);
    const projected = try infer.projectValueEffect(value, .{ .field = 0 });
    try std.testing.expect(projected.task_output.?.receipt.eql(path));
    try std.testing.expect(projected.task_output.?.projection[0].eql(.{ .field = 0 }));
    try std.testing.expect((try infer.projectValueEffect(value, .dereference)).task_output == null);

    const source: primitives.SourceRef = .{ .file_index = 0, .offset = 0 };
    const name: primitives.StringRange = .{ .start = 0, .len = 0 };
    try graph.types.append(allocator, .{ .builtin = .UInt8 });
    try graph.bindings.append(allocator, .{ .name = name, .source = source, .ty = @enumFromInt(0), .mutability = .constant });
    try graph.binding_refs.append(allocator, @enumFromInt(0));
    try graph.functions.append(allocator, .{ .declaration = @enumFromInt(0), .input = .{ .start = 0, .len = 0 }, .output = .{ .start = 0, .len = 0 }, .input_bindings = .{ .start = 0, .len = 1 } });
    try graph.nodes.append(allocator, .{ .source = source, .ty = @enumFromInt(0), .content = .{ .binding_use = @enumFromInt(0) } });
    const substituted = try infer.substituteOutput(@enumFromInt(0), with_dependency, &.{.{ .name = name, .value = @enumFromInt(0) }});
    try std.testing.expect(substituted.task_output != null);
    try std.testing.expect(substituted.task_output.?.receipt.eql(path));
}

test "staged task cleanup evidence requires agreement across alternatives" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var graph: graph_mod.GlobalSemanticGraph = .{};
    var engine = summaries.Engine.init(a);
    defer engine.deinit();
    var infer = Infer.init(a, &graph, &engine);
    defer infer.deinit();
    const recipe: facts.ValueEffect = .{ .virtual_receiver_input = .{ .input_index = 0 } };
    const same_recipe = recipe;
    const other_recipe: facts.ValueEffect = .{ .virtual_receiver_input = .{ .input_index = 1 } };
    const first: facts.ValueEffect = .{ .staged_output = &recipe };
    const second: facts.ValueEffect = .{ .staged_output = &same_recipe, .explicit_dependency = true };
    const different: facts.ValueEffect = .{ .staged_output = &other_recipe };
    try std.testing.expect((try infer.joinStorageAlternatives(null, first, second)).staged_output == &recipe);
    try std.testing.expect((try infer.joinStorageAlternatives(null, first, different)).staged_output == null);
    try std.testing.expect((try infer.joinStorageAlternatives(null, first, .{})).staged_output == null);

    const arguments: []const graph_mod.ValueField = &.{.{ .name = .{ .start = 0, .len = 0 }, .value = @enumFromInt(0) }};
    var entries = [_]Infer.ArgumentFacts{.{ .effect = .{ .virtual_receiver_input = .{ .input_index = 3 } } }};
    var context: Infer.SubstitutionContext = .{ .infer = &infer, .function = @enumFromInt(0), .arguments = arguments, .entries = &entries };
    const forwarded = try infer.substituteOutputInContext(first, null, &context);
    try std.testing.expectEqual(@as(u32, 3), forwarded.staged_output.?.virtual_receiver_input.?.input_index);
    try std.testing.expect(forwarded.virtual_receiver_input == null);

    var aggregate = recipe;
    aggregate.fields = &.{.{ .index = 0, .value = &same_recipe }};
    try std.testing.expect((try infer.projectStagedOutput(aggregate, .{ .field = 0 })).virtual_receiver_input.?.eql(recipe.virtual_receiver_input.?));
    try std.testing.expect(facts.isEmptyValue(try infer.projectStagedOutput(aggregate, .{ .field = 1 })));
    aggregate.fields_are_updates = true;
    try std.testing.expect((try infer.projectStagedOutput(aggregate, .{ .field = 1 })).virtual_receiver_input.?.eql(.{
        .input_index = 0,
        .projections = &.{.{ .field = 1 }},
    }));
}

test "task submission alternatives cannot supply missing field guarantees" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var graph: graph_mod.GlobalSemanticGraph = .{};
    defer graph.deinit(a);
    try graph.types.appendSlice(a, &.{
        .{ .builtin = .UInt8 },
        .{ .structural = .{ .fields = .{ .start = 0, .len = 1 } } },
    });
    try graph.fields.append(a, .{ .name = .{ .start = 0, .len = 0 }, .source = .{ .file_index = 0, .offset = 0 }, .ty = @enumFromInt(0) });
    var engine = summaries.Engine.init(a);
    defer engine.deinit();
    var infer = Infer.init(a, &graph, &engine);
    defer infer.deinit();
    const known: facts.ValueEffect = .{ .virtual_no_access = &.{0} };
    const input: facts.ValueEffect = .{ .fields = &.{.{ .index = 0, .value = &known }} };
    const left: facts.FreshExecution = .{ .source = 0, .input_type = 1, .inputs = &input };
    const right: facts.FreshExecution = .{ .source = 0, .input_type = 1, .inputs = &facts.empty_value_effect };
    const same = try infer.mergeFreshExecutions(&.{left}, &.{left});
    try std.testing.expectEqual(@as(usize, 1), same[0].inputs.fields[0].value.virtual_no_access.len);
    const joined = try infer.mergeFreshExecutions(&.{left}, &.{right});
    try std.testing.expectEqual(@as(usize, 0), joined[0].inputs.fields[0].value.virtual_no_access.len);
}
