//! Exercise the same relation algebra on specialized semantic graph nodes.
//! The input coordinates model initialized, plain Boolean storage. Effects
//! outside this model are unsupported rather than interpreted as identity.
const std = @import("std");
const graph = @import("../global/graph.zig");
const replacement_plan = @import("../global/replacement.zig");
const types = @import("../global/types.zig");
const value_shape = @import("value_shape.zig");
const flow_mod = @import("structured_flow.zig");
const decision = @import("decision_transformer.zig");
const Product = @import("relation_product.zig").Product;
const Slot = @import("decision_transformer.zig").Slot;
const Cancellation = @import("finite_dataflow.zig").Cancellation;

const ResultStorage = union(enum) {
    plain,
    owner,
    owning_choice: graph.GlobalVariantId,

    fn metadataWidth(self: ResultStorage) usize {
        return if (self == .owning_choice) 2 else 0;
    }
};

/// A null arity selects an already instantiated caller-frame effect.
/// Otherwise the effect uses densely indexed formal Boolean cells.
pub const ResolvedCall = struct {
    callee: graph.GlobalFunctionId,
    effect: Product,
    formal_count: ?usize = null,
    /// Exact unsigned field coordinates exported after ordinary formals.
    unsigned_fields: []const UnsignedField = &.{},
    /// Argument ordinals whose observed generations occupy extra
    /// coordinates immediately after the formal bindings.
    observations: []const Observation = &.{},

    /// The result tag follows the argument, observation and field cells.
    result_type: ?graph.GlobalTypeId = null,
    opaque_outputs: []const graph.GlobalBindingId = &.{},
    result_storage: ResultStorage = .plain,
    /// Provenance coordinates follow the ordinary result payload cells.
    result_origin_count: usize = 0,
    /// Prefix offsets for the provenance cells of owning arguments.
    argument_origin_offsets: []const usize = &.{},
    owning_arguments: []const usize = &.{},
    copied_bit_arguments: []const usize = &.{},
    untracked_scalar_arguments: []const usize = &.{},
    pub const Observation = struct {
        argument: usize,
        field: ?u32 = null,
        initialized: bool = false,
        read_only: bool = false,
        stored_reference: bool = false,

        fn width(self: Observation) usize {
            return 1 + @as(usize, @intFromBool(self.initialized));
        }
    };

    pub const UnsignedField = struct { argument: usize, field: u32, ty: graph.GlobalTypeId, by_value: bool = false };

    const Layout = struct {
        scalar_start: usize,
        result_start: usize,
        origins_start: usize,
        width: usize,
    };

    fn layout(self: ResolvedCall, semantic: *const graph.GlobalSemanticGraph, shared_width: usize) !Layout {
        const count = self.formal_count orelse return .{
            .scalar_start = shared_width,
            .result_start = shared_width,
            .origins_start = shared_width,
            .width = shared_width,
        };
        var scalar_start = count;
        for (self.observations) |observation| {
            if (observation.argument >= count) return error.InvalidEvidenceCoordinate;
            scalar_start = try std.math.add(usize, scalar_start, observation.width());
        }
        var result_start = scalar_start;
        for (self.unsigned_fields) |field| {
            if (field.argument >= count) return error.InvalidEvidenceCoordinate;
            result_start = try std.math.add(usize, result_start, try unsignedWidth(semantic, field.ty));
        }
        const result_width = if (self.result_type != null)
            try std.math.add(usize, 1 + self.result_storage.metadataWidth(), self.result_origin_count)
        else
            self.opaque_outputs.len;
        const origins_start = try std.math.add(usize, result_start, result_width);
        const offsets = self.argument_origin_offsets;
        if (offsets.len != 0 and offsets.len != self.owning_arguments.len + 1) return error.InvalidEvidenceCoordinate;
        const origins_width = if (offsets.len == 0) 0 else offsets[offsets.len - 1];
        return .{
            .scalar_start = scalar_start,
            .result_start = result_start,
            .origins_start = origins_start,
            .width = try std.math.add(usize, origins_start, origins_width),
        };
    }

    fn projectCopiedArguments(self: ResolvedCall, effect: Product, semantic: *const graph.GlobalSemanticGraph, context: *decision.Context, arena: std.mem.Allocator) !Product {
        if (self.copied_bit_arguments.len == 0 and self.unsigned_fields.len == 0) return effect;
        var copied: std.ArrayList(Slot) = .empty;
        defer copied.deinit(context.allocator);
        for (self.copied_bit_arguments) |argument| try copied.append(context.allocator, @enumFromInt(argument));
        if (self.unsigned_fields.len != 0) {
            var cursor = (try self.layout(semantic, 0)).scalar_start;
            var bit: usize = 0;
            while (true) : (bit += 1) {
                const previous = cursor;
                for (self.unsigned_fields) |field| {
                    if (bit >= try unsignedWidth(semantic, field.ty)) continue;
                    if (field.by_value) {
                        if (bit == 0 and std.mem.indexOfScalar(Slot, copied.items, @enumFromInt(field.argument)) == null)
                            try copied.append(context.allocator, @enumFromInt(field.argument));
                        try copied.append(context.allocator, @enumFromInt(cursor));
                    }
                    cursor += 1;
                }
                if (previous == cursor) break;
            }
        }
        if (copied.items.len == 0) return effect;
        return effect.frameCopiedOutputs(copied.items, context, arena);
    }
};

/// Exact targets supplied for an initialized reference input. Its coordinate
/// is a selector bit, independent of its target cells and their contents.
pub const ReferenceInput = struct {
    binding: graph.GlobalBindingId,
    targets: [2]graph.GlobalBindingId,
    live: ?Slot = null,
};

pub const Evidence = struct {
    procedure_summaries: ?*ProcedureSummaries = null,
    extra_slots: usize = 0,
    /// Initialized scalar cells use exact bits appended after extra_slots.
    /// Coordinates are interleaved by significance across inputs.
    /// Observation cells immediately before the final (result) binding.
    result_prefix_slots: usize = 0,
    unsigned_cells: []const UnsignedCell = &.{},
    /// Enable exact private unsigned cells for snapshot experiments.
    model_unsigned_locals: bool = false,
    opaque_unsigned_inputs: []const graph.GlobalBindingId = &.{},
    /// Allow safety-only evaluation of scalar fields through these borrows.
    opaque_unsigned_reads: bool = false,
    references: []const ReferenceInput = &.{},
    /// Explicitly bound live, exact referents. These bindings name their
    /// pointee cells in the frame, with no separately modeled handle slot.
    exact_referents: []const graph.GlobalBindingId = &.{},
    /// Whole lexical storage cells whose bits denote cleanup custody.
    custody: []const graph.GlobalBindingId = &.{},
    /// Provenance classes share the same order in every represented place.
    custody_origins: []const CustodyOrigins = &.{},
    track_owner_fields: bool = false,
    choice_payloads: []const ChoicePayload = &.{},
    /// Materialized plain values at a fragment entry. Their binding
    /// coordinates describe initialization rather than payload bits.
    /// Callee-owned result storage starts vacant, independently of its caller.
    fresh_result: ?graph.GlobalBindingId = null,
    fresh_owner_result: ?graph.GlobalBindingId = null,
    fresh_unsigned_result: ?graph.GlobalBindingId = null,
    opaque_outputs: []const graph.GlobalBindingId = &.{},
    consumed_formals: []const graph.GlobalBindingId = &.{},
    opaque_retention: []const OpaqueRetention = &.{},
    relocations: []const Relocation = &.{},
    value_observations: []const ValueObservation = &.{},

    observed_backings: []const ObservedBacking = &.{},
    // Tests can inspect the inferred local observation bits on return.
    retain_local_observations: bool = false,

    authority: []const Authority = &.{},
    virtual_handles: []const VirtualHandle = &.{},
    virtual_methods: []const VirtualMethod = &.{},

    pub const UnsignedCell = struct {
        binding: graph.GlobalBindingId,
        /// One immutable value field, or a field of an exact live entry borrow.
        field: ?u32 = null,
    };

    /// The provider establishes region membership and supplies a
    /// conservative dependency projection for the moved value.
    pub const OpaqueRetention = struct {
        anchor: graph.GlobalBindingId,
        source: graph.GlobalBindingId,
        destination: ?graph.GlobalBindingId = null,
        dependencies: []const decision.Relation.Dependency,
        /// When present, destination is the queried slot. The provider
        /// certifies that written is the evaluated index of the actual
        /// destination and that the actual slot is separate from the
        /// source in this domain.
        index: ?IndexProjection = null,

        pub const IndexProjection = struct {
            queried: graph.GlobalNodeId,
            /// Pointwise custody cell when the selected position has
            /// no lexical binding in the semantic graph.
            resident: ?Slot = null,
            /// Write authority for the evaluated indexed destination.
            write: Slot,
            /// Vacancy of the evaluated destination when it is outside
            /// the tracked point. Required only on the unequal branch.
            other_vacant: Slot,
            /// Omit to recover the validated index from allocation-slot establishment.
            written: ?graph.GlobalNodeId = null,
        };
    };

    /// The observed value occupies this storage coordinate. Its live bit
    /// describes the captured generation, independently of the backing.
    pub const ValueObservation = struct { storage: Slot, live: Slot };

    /// Exact cells for the two evaluated slots of an opaque relocation.
    /// Admission must establish separation and that the value can
    /// outlive retirement of its source backing.
    pub const Relocation = struct {
        statement: graph.GlobalNodeId,
        source: Slot,
        destination: Slot,
        authority: Slot,
        relocatable: Slot,
        /// Disjointness of the evaluated storage ranges, independent of
        /// whether their symbolic coordinates or observed generations differ.
        separation: union(enum) {
            obligation: Slot,
            /// Coordinates from a certified partition of the evaluated
            /// ranges. An origin label alone cannot certify this partition.
            partition: []const Product.RangeMembership,
            /// Use the checked indices of two equal-layout slots of the
            /// same immutable backing snapshot.
            evaluated_indices,
            /// Use a matching checked range or backing reservation.
            checked,
        } = .checked,
        /// Conservative dependencies of the moved value and their
        /// coordinates in the destination domain. The source domain
        /// keeps its may-dependencies until certified empty.
        dependencies: []const decision.Relation.Dependency = &.{},
    };

    /// A saved generation carried by an allocation reference.
    pub const ObservedBacking = struct {
        binding: graph.GlobalBindingId,
        live: Slot,
        field: ?u32 = null,
        stored_reference: bool = false,
        read_only_projection: bool = false,
        /// Initialization of the current value, independent of saved validity.
        initialized: ?Slot = null,
    };

    /// Explicit coordinates for the initialized choice and its sole
    /// owning payload. The binding's ordinary coordinate stores the tag.
    pub const ChoicePayload = struct {
        binding: graph.GlobalBindingId,
        variant: graph.GlobalVariantId,
        initialized: Slot,
        occupied: Slot,
    };

    pub const CustodyOrigins = struct {
        binding: graph.GlobalBindingId,
        classes: []const Slot,
    };

    pub const VirtualHandle = struct {
        binding: graph.GlobalBindingId,
        /// Ordered exact receiver-region coordinates, separate from the handle.
        regions: []const graph.GlobalBindingId,
        live: ?Slot = null,
    };

    pub const VirtualMethod = struct {
        registry: graph.GlobalVirtualRegistryId,
        method: u32,
        /// Checked externally for every permitted implementation. Formal
        /// coordinates are receiver regions followed by explicit arguments.
        effect: Product,
        arity: usize,
    };

    pub const Authority = struct {
        binding: graph.GlobalBindingId,
        read: ?Slot = null,
        write: ?Slot = null,
    };
};

pub const ReservationCheck = struct {
    statement: graph.GlobalNodeId,
    operands: [2]graph.GlobalNodeId,
    separated: Slot,
};

pub const InferredProduct = struct {
    solve_stats: @import("finite_dataflow.zig").SolveStats,
    effect: Product,
    width: usize,
    /// Diagnostic-only checks retained with local observations.
    reservation_checks: []const ReservationCheck = &.{},
};

/// Demand-driven summaries share the decision context and keep their
/// published factors in the session arena.
pub const ProcedureSummaries = struct {
    semantic: *const graph.GlobalSemanticGraph,
    context: *decision.Context,
    arena: std.mem.Allocator,
    cancellation: Cancellation = .{},
    entries: std.AutoHashMapUnmanaged(graph.GlobalFunctionId, Entry) = .empty,
    components: std.AutoHashMapUnmanaged(graph.GlobalFunctionId, []const GroupMember) = .empty,

    const Entry = union(enum) {
        active,
        complete: ResolvedCall,
    };

    pub fn deinit(self: *ProcedureSummaries) void {
        self.entries.deinit(self.context.allocator);
        self.components.deinit(self.context.allocator);
    }

    pub fn infer(self: *ProcedureSummaries, id: graph.GlobalFunctionId) anyerror!?ResolvedCall {
        try self.cancellation.check();
        if (@intFromEnum(id) >= self.semantic.functions.items.len) return null;
        if (self.entries.get(id)) |entry| return switch (entry) {
            .active => error.MissingCallTransformer,
            .complete => |summary| summary,
        };
        if (!self.components.contains(id)) {
            var walk: ComponentDiscovery = .{ .session = self };
            defer walk.deinit();
            _ = try walk.visit(id);
        }
        const members = self.components.get(id).?;
        if (members.len == 0) return null;
        const allocator = self.context.allocator;
        const summaries = try allocator.alloc(ResolvedCall, members.len);
        defer allocator.free(summaries);
        try self.entries.ensureUnusedCapacity(allocator, @intCast(members.len));
        for (members) |member| self.entries.putAssumeCapacityNoClobber(member.function, .active);
        errdefer for (members) |member| {
            _ = self.entries.remove(member.function);
        };
        try inferSummaryGroupWithSession(self, &.{}, members, summaries, self.arena);
        for (members, summaries) |member, summary| {
            self.entries.getPtr(member.function).?.* = .{ .complete = summary };
        }
        return self.entries.get(id).?.complete;
    }

    const ComponentDiscovery = struct {
        session: *ProcedureSummaries,
        active: std.AutoHashMapUnmanaged(graph.GlobalFunctionId, usize) = .empty,
        stack: std.ArrayList(PendingMember) = .empty,

        const Call = @FieldType(graph.Node.Content, "function_call");
        const PendingMember = struct {
            member: GroupMember,
            calls: std.ArrayList(Call) = .empty,
        };

        fn deinit(self: *ComponentDiscovery) void {
            self.active.deinit(self.session.context.allocator);
            for (self.stack.items) |*pending| pending.calls.deinit(self.session.context.allocator);
            self.stack.deinit(self.session.context.allocator);
        }

        // A dependency still on the stack gives the earliest member
        // reachable from this subtree. Published components are closed.
        fn visit(self: *ComponentDiscovery, id: graph.GlobalFunctionId) anyerror!?usize {
            const session = self.session;
            try session.cancellation.check();
            if (@intFromEnum(id) >= session.semantic.functions.items.len or session.components.contains(id)) return null;
            if (self.active.get(id)) |index| return index;
            const allocator = session.context.allocator;
            const member = (try GroupMember.fromFunction(session.semantic, id, session.arena)) orelse {
                try session.components.put(allocator, id, &.{});
                return null;
            };

            const index = self.stack.items.len;
            try self.stack.append(allocator, .{ .member = member });
            try self.active.put(allocator, id, index);
            var earliest = index;
            const flow = try flow_mod.Flow.lower(allocator, session.semantic, member.body);
            defer flow.deinit(allocator);
            const semantic = session.semantic;
            var observed_fields: std.ArrayList(BorrowedField) = .empty;
            for (flow.blocks) |block| {
                const calls = actionCalls(semantic, block.action);
                if (member.observed_referents.len != 0)
                    try collectLocalStoredObservations(semantic, block.action, calls, member.observed_referents, &observed_fields, session.arena);
                for (calls) |maybe_call| {
                    const dependency = maybe_call orelse continue;
                    if (member.observed_referents.len != 0 and dependency.callee_value == null)
                        try self.stack.items[index].calls.append(allocator, dependency);
                    if (dependency.callee_value == null) {
                        if (try self.visit(dependency.callee)) |back_edge| earliest = @min(earliest, back_edge);
                    }
                }
            }
            self.stack.items[index].member.observed_fields = observed_fields.items;
            if (earliest != index) return earliest;

            const suffix = self.stack.items[index..];
            try session.components.ensureUnusedCapacity(allocator, @intCast(suffix.len));
            const component = try session.arena.alloc(GroupMember, suffix.len);
            for (component, suffix) |*item, pending| item.* = pending.member;
            try self.propagateStoredObservations(component, suffix);
            for (component) |item| {
                session.components.putAssumeCapacityNoClobber(item.function, component);
                _ = self.active.remove(item.function);
            }
            for (suffix) |*pending| pending.calls.deinit(allocator);
            self.stack.shrinkRetainingCapacity(index);
            return null;
        }
        fn propagateStoredObservations(self: *ComponentDiscovery, component: []GroupMember, pending_members: []const PendingMember) !void {
            const session = self.session;
            const semantic = session.semantic;
            const scratch = session.context.allocator;
            var changed = true;
            while (changed) {
                try session.cancellation.check();
                changed = false;
                for (component, pending_members) |*member, pending| {
                    if (member.observed_referents.len == 0) continue;
                    var fields: std.ArrayList(BorrowedField) = .empty;
                    defer fields.deinit(scratch);
                    try fields.appendSlice(scratch, member.observed_fields);
                    for (pending.calls.items) |call| {
                        const callee_group = session.components.get(call.callee) orelse component;
                        const callee = for (callee_group) |candidate| {
                            if (candidate.function == call.callee) break candidate;
                        } else continue;
                        const input = semantic.node(call.input).content;
                        if (input != .struct_value_literal) continue;
                        const actuals = input.struct_value_literal.fields;
                        const formals = callee.formals orelse continue;
                        for (callee.observed_fields) |projection| {
                            const ordinal = std.mem.indexOfScalar(graph.GlobalBindingId, formals, projection.binding) orelse continue;
                            if (ordinal >= actuals.len) continue;
                            const actual = semantic.value_fields.items[actuals.start + ordinal].value;
                            const value = semantic.node(forwardedReferenceOperand(semantic, actual));
                            if (value.content != .binding_use) continue;
                            const binding = value.content.binding_use;
                            if (std.mem.indexOfScalar(graph.GlobalBindingId, member.observed_referents, binding) == null) continue;
                            if (!types.equal(semantic, semantic.binding(binding).ty, semantic.binding(projection.binding).ty)) continue;
                            try appendStoredObservation(&fields, .{ .binding = binding, .field = projection.field, .stored = projection.stored }, scratch);
                        }
                    }
                    if (fields.items.len == member.observed_fields.len) continue;
                    member.observed_fields = try session.arena.dupe(BorrowedField, fields.items);
                    changed = true;
                }
            }
        }
    };
};

/// Infer in callee coordinates. The caller's arena owns the factors and
/// their footprints, so the result can be used as a modular call effect.
fn inferProduct(
    semantic: *const graph.GlobalSemanticGraph,
    body: graph.GlobalBlockId,
    bindings: []const graph.GlobalBindingId,
    calls: []const ResolvedCall,
    evidence: Evidence,
    context: *decision.Context,
    arena: std.mem.Allocator,
    cancellation: Cancellation,
) !?InferredProduct {
    const flow = try flow_mod.Flow.lower(context.allocator, semantic, body);
    defer flow.deinit(context.allocator);
    return inferProductFlow(semantic, body, flow, bindings, calls, evidence, context, arena, cancellation);
}

/// Interpret an actual call statement at a cut point. Entry evidence
/// describes that point; a result proves only the selected statement.
pub fn inferCallEffect(
    semantic: *const graph.GlobalSemanticGraph,
    body: graph.GlobalBlockId,
    statement: graph.GlobalNodeId,
    bindings: []const graph.GlobalBindingId,
    calls: []const ResolvedCall,
    evidence: Evidence,
    context: *decision.Context,
    arena: std.mem.Allocator,
) !?InferredProduct {
    if (semantic.node(statement).content != .function_call) return error.UnsupportedTransformerNode;
    return inferStatementSequence(semantic, body, &.{statement}, bindings, calls, evidence, context, arena);
}

/// Interpret a consecutive statement interval with explicit
/// entry evidence at the cut point.
pub fn inferStatementSequence(
    semantic: *const graph.GlobalSemanticGraph,
    body: graph.GlobalBlockId,
    statements: []const graph.GlobalNodeId,
    bindings: []const graph.GlobalBindingId,
    calls: []const ResolvedCall,
    evidence: Evidence,
    context: *decision.Context,
    arena: std.mem.Allocator,
) !?InferredProduct {
    const block = semantic.blocks.items[@intFromEnum(body)];
    const nodes = semantic.node_refs.items[block.nodes.start..][0..block.nodes.len];
    if (statements.len == 0 or std.mem.indexOf(graph.GlobalNodeId, nodes, statements) == null)
        return error.UnsupportedTransformerNode;
    const flow = try flow_mod.Flow.lowerStatements(context.allocator, semantic, statements);
    defer flow.deinit(context.allocator);
    return inferProductFlow(semantic, body, flow, bindings, calls, evidence, context, arena, .{});
}

fn inferProductFlow(
    semantic: *const graph.GlobalSemanticGraph,
    body: graph.GlobalBlockId,
    flow: flow_mod.Flow,
    bindings: []const graph.GlobalBindingId,
    calls: []const ResolvedCall,
    evidence: Evidence,
    context: *decision.Context,
    arena: std.mem.Allocator,
    cancellation: Cancellation,
) !?InferredProduct {
    if (evidence.procedure_summaries) |session| {
        if (session.semantic != semantic or session.context != context)
            return error.InvalidEvidenceCoordinate;
    }
    const allocator = context.allocator;
    const headers = try allocator.alloc(?Product, flow.blocks.len);
    defer allocator.free(headers);
    @memset(headers, null);
    var observations: std.ArrayList(CustodyObservation) = .empty;
    defer observations.deinit(allocator);
    if (evidence.result_prefix_slots > evidence.extra_slots or
        (evidence.result_prefix_slots != 0 and bindings.len == 0)) return error.InvalidEvidenceCoordinate;
    const unsigned_start = try std.math.add(usize, bindings.len, evidence.extra_slots);
    var frame_prefix_width = unsigned_start;
    var scalar_record: ?graph.GlobalBindingId = null;
    for (evidence.unsigned_cells, 0..) |cell, index| {
        if (semantic.binding(cell.binding).deferred_initialization or
            std.mem.indexOfScalar(graph.GlobalBindingId, evidence.custody, cell.binding) != null or
            std.mem.indexOfScalar(graph.GlobalBindingId, bindings, cell.binding) == null or
            unsignedCellIndex(evidence.unsigned_cells[0..index], cell) != null)
            return error.InvalidEvidenceCoordinate;
        if (cell.field != null) {
            const binding = semantic.binding(cell.binding);
            if (binding.mutability != .constant) return error.InvalidEvidenceCoordinate;
            if (semantic.semanticType(binding.ty) == .pointer) {
                if (std.mem.indexOfScalar(graph.GlobalBindingId, evidence.exact_referents, cell.binding) == null or
                    (scalar_record != null and scalar_record.? != cell.binding))
                    return error.InvalidEvidenceCoordinate;
                scalar_record = cell.binding;
            }
        }
        frame_prefix_width = try std.math.add(usize, frame_prefix_width, try unsignedWidth(semantic, try unsignedCellType(semantic, cell)));
    }
    const unsigned_end = frame_prefix_width;
    var reservation_checks: std.ArrayList(ReservationCheck) = .empty;
    defer reservation_checks.deinit(allocator);
    for (flow.blocks) |block| {
        if (block.action != .statement) continue;
        const statement = block.action.statement;
        const operands = checkedOperands(semantic, statement) orelse continue;
        if (operands != .allocations) continue;
        for (reservation_checks.items) |previous| {
            if (previous.statement == statement) break;
        } else {
            try reservation_checks.append(allocator, .{
                .statement = statement,
                .operands = operands.allocations,
                .separated = @enumFromInt(frame_prefix_width),
            });
            frame_prefix_width = try std.math.add(usize, frame_prefix_width, 1);
        }
    }
    var custody: std.ArrayList(graph.GlobalBindingId) = .empty;
    defer custody.deinit(allocator);
    try custody.appendSlice(allocator, evidence.custody);
    var choice_payloads: std.ArrayList(Evidence.ChoicePayload) = .empty;
    defer choice_payloads.deinit(allocator);
    try choice_payloads.appendSlice(allocator, evidence.choice_payloads);
    var local_choices: std.ArrayList(graph.GlobalBindingId) = .empty;
    defer local_choices.deinit(allocator);
    var unsigned_locals: std.ArrayList(graph.GlobalBindingId) = .empty;
    defer unsigned_locals.deinit(allocator);
    var scalar_locals: std.ArrayList(graph.GlobalBindingId) = .empty;
    defer scalar_locals.deinit(allocator);
    {
        for (flow.blocks) |block| {
            if (block.action != .statement) continue;
            const node = semantic.node(block.action.statement).content;
            const id = switch (node) {
                .binding_declaration => |binding| binding,
                .replacement => (try replacement_plan.plan(semantic, block.action.statement)).prepared,
                else => continue,
            };
            if (std.mem.indexOfScalar(graph.GlobalBindingId, bindings, id) != null or
                std.mem.indexOfScalar(graph.GlobalBindingId, custody.items, id) != null) continue;
            const local = semantic.binding(id);
            if (local.deferred_initialization) continue;
            const local_type = semantic.semanticType(local.ty);
            if ((local_type == .builtin and local_type.builtin == .Bool) or value_shape.plainBinaryChoice(semantic, local.ty) != null) {
                if (std.mem.indexOfScalar(graph.GlobalBindingId, scalar_locals.items, id) == null)
                    try scalar_locals.append(allocator, id);
                continue;
            }
            if (node == .binding_declaration and value_shape.owningChoiceVariant(semantic, local.ty) != null) {
                if (std.mem.indexOfScalar(graph.GlobalBindingId, scalar_locals.items, id) == null) {
                    try scalar_locals.append(allocator, id);
                    try local_choices.append(allocator, id);
                }
                continue;
            }
            if (node == .binding_declaration and local.mutability == .constant and evidence.model_unsigned_locals) {
                if (unsignedWidth(semantic, local.ty)) |_| {
                    if (std.mem.indexOfScalar(graph.GlobalBindingId, unsigned_locals.items, id) == null)
                        try unsigned_locals.append(allocator, id);
                    continue;
                } else |err| if (err != error.UnsupportedTransformerNode) return err;
            }
            if (node == .binding_declaration and evidence.opaque_unsigned_reads and untrackedUnsigned(semantic, local.ty)) {
                if (std.mem.indexOfScalar(graph.GlobalBindingId, scalar_locals.items, id) == null)
                    try scalar_locals.append(allocator, id);
                continue;
            }
            if (node == .binding_declaration and value_shape.isUnsignedRecord(semantic, local.ty)) {
                if (std.mem.indexOfScalar(graph.GlobalBindingId, scalar_locals.items, id) == null)
                    try scalar_locals.append(allocator, id);
                continue;
            }
            const initializer = local.initialization orelse continue;
            if (types.hasDestructor(semantic, local.ty) and
                (semantic.node(initializer).content == .move_value or resultCall(semantic, initializer) != null))
                try custody.append(allocator, id);
        }
    }
    var plain_payloads: std.ArrayList(graph.GlobalBindingId) = .empty;
    defer plain_payloads.deinit(allocator);
    var case_owners: std.ArrayList(graph.GlobalSwitchCaseId) = .empty;
    defer case_owners.deinit(allocator);
    for (flow.blocks) |block| {
        if (block.action != .switch_case) continue;
        const id = block.action.switch_case.case;
        const case = semantic.switch_cases.items[@intFromEnum(id)];
        const target = case.payload_binding orelse continue;
        if ((case.payload_mode != .move and case.payload_mode != .value) or
            std.mem.indexOfScalar(graph.GlobalBindingId, bindings, target) != null) continue;
        const selection = semantic.switches.items[@intFromEnum(block.action.switch_case.selection)];
        const scrutinee = semantic.node(selection.expression).content;
        if (scrutinee != .binding_use) continue;
        const variant = for (evidence.choice_payloads) |payload| {
            if (payload.binding == scrutinee.binding_use) break payload.variant;
        } else if (std.mem.indexOfScalar(graph.GlobalBindingId, local_choices.items, scrutinee.binding_use) != null)
            value_shape.owningChoiceVariant(semantic, semantic.binding(scrutinee.binding_use).ty).?
        else
            continue;
        if (case.variant != variant) {
            if (value_shape.isPlainValue(semantic, semantic.binding(target).ty) and
                std.mem.indexOfScalar(graph.GlobalBindingId, plain_payloads.items, target) == null)
            {
                try plain_payloads.append(allocator, target);
                try scalar_locals.append(allocator, target);
            }
            continue;
        }
        if (case.payload_mode != .move) continue;
        if (std.mem.indexOfScalar(graph.GlobalBindingId, custody.items, target) == null)
            try custody.append(allocator, target);
        if (std.mem.indexOfScalar(graph.GlobalSwitchCaseId, case_owners.items, id) == null)
            try case_owners.append(allocator, id);
    }
    const local_owners = custody.items[evidence.custody.len..];
    const scalar_start = try std.math.add(usize, frame_prefix_width, local_owners.len);
    var width = try std.math.add(usize, scalar_start, scalar_locals.items.len);
    const unsigned_local_start = width;
    for (unsigned_locals.items) |binding|
        width = try std.math.add(usize, width, try unsignedWidth(semantic, semantic.binding(binding).ty));
    if (custody.items.len != 0) {
        // Resolve immutable copies from their observed source. Index the
        // uses once because flow lowering need not preserve source order.
        const Copy = struct { binding: graph.GlobalBindingId, next: ?usize };
        var uses: std.AutoHashMapUnmanaged(graph.GlobalBindingId, usize) = .empty;
        defer uses.deinit(allocator);
        var copies: std.ArrayList(Copy) = .empty;
        defer copies.deinit(allocator);
        var seen: std.AutoHashMapUnmanaged(graph.GlobalBindingId, void) = .empty;
        defer seen.deinit(allocator);

        for (flow.blocks) |block| {
            if (block.action != .statement) continue;
            const node = semantic.node(block.action.statement).content;
            if (node != .binding_declaration) continue;
            const binding = node.binding_declaration;
            const local = semantic.binding(binding);
            if (local.mutability != .constant or local.deferred_initialization) continue;
            const initializer = local.initialization orelse continue;
            const ty = semantic.semanticType(local.ty);
            const receiver = if (ty == .virtual)
                localVirtualReceiver(semantic, initializer, local.ty) orelse continue
            else if (ty == .pointer)
                initializer
            else
                continue;
            if ((try seen.getOrPut(allocator, binding)).found_existing) continue;
            if (freshCustodyTarget(semantic, custody.items, receiver)) |target| {
                try observations.append(allocator, .{ .binding = binding, .target = target, .live = @enumFromInt(width) });
                width = try std.math.add(usize, width, 1);
            } else {
                const value = semantic.node(forwardedReferenceOperand(semantic, receiver)).content;
                if (value != .binding_use) continue;
                const head = try uses.getOrPut(allocator, value.binding_use);
                const next = if (head.found_existing) head.value_ptr.* else null;
                head.value_ptr.* = copies.items.len;
                try copies.append(allocator, .{ .binding = binding, .next = next });
            }
        }
        var cursor: usize = 0;
        while (cursor < observations.items.len) : (cursor += 1) {
            const source = observations.items[cursor];
            const head = uses.fetchRemove(source.binding) orelse continue;
            var next: ?usize = head.value;
            while (next) |index| {
                const copy = copies.items[index];
                try observations.append(allocator, .{ .binding = copy.binding, .target = source.target, .live = @enumFromInt(width) });
                width = try std.math.add(usize, width, 1);
                next = copy.next;
            }
        }
    }
    for (local_choices.items) |binding| {
        const end = try std.math.add(usize, width, 2);
        try choice_payloads.append(allocator, .{
            .binding = binding,
            .variant = value_shape.owningChoiceVariant(semantic, semantic.binding(binding).ty).?,
            .initialized = @enumFromInt(width),
            .occupied = @enumFromInt(width + 1),
        });
        width = end;
    }
    var workspace = std.heap.ArenaAllocator.init(allocator);
    defer workspace.deinit();
    const scratch = workspace.allocator();
    var origins: std.ArrayList(Evidence.CustodyOrigins) = .empty;
    try origins.appendSlice(scratch, evidence.custody_origins);
    if (evidence.custody_origins.len != 0) {
        const classes = evidence.custody_origins[0].classes.len;
        if (!evidence.track_owner_fields) for (evidence.custody_origins) |origin| {
            if (origin.classes.len != classes) return error.InvalidEvidenceCoordinate;
        };
        for ([_][]const graph.GlobalBindingId{ local_owners, local_choices.items }) |locals| {
            for (locals) |binding| {
                for (evidence.custody_origins) |origin| {
                    if (origin.binding == binding) break;
                } else {
                    const count = if (evidence.track_owner_fields) ownerOriginWidth(semantic, semantic.binding(binding).ty) else classes;
                    const end = try std.math.add(usize, width, count);
                    const cells = try scratch.alloc(Slot, count);
                    for (cells, width..end) |*cell, index| cell.* = @enumFromInt(index);
                    try origins.append(scratch, .{ .binding = binding, .classes = cells });
                    width = end;
                }
            }
        }
    }
    var storage_authorizations: std.ArrayList(StorageAuthorization) = .empty;
    for (scalar_locals.items) |binding| {
        const local = semantic.binding(binding);
        if (!untrackedUnsigned(semantic, local.ty)) continue;
        const initializer = local.initialization orelse continue;
        const call = resultCall(semantic, initializer) orelse continue;
        if (!producesStorageAuthorization(semantic, call)) continue;
        try storage_authorizations.append(scratch, .{
            .binding = binding,
            .live = @enumFromInt(width),
            .available = @enumFromInt(width + 1),
        });
        width = try std.math.add(usize, width, 2);
    }
    const runtime_proof_start = width;
    for (evidence.relocations) |relocation| {
        if (relocation.separation == .checked) width = try std.math.add(usize, width, 1);
    }
    const footprint = try scratch.alloc(Slot, width);
    for (footprint, 0..) |*slot, index| slot.* = @enumFromInt(index);
    const unsigned_order = if (unsigned_locals.items.len == 0)
        footprint
    else
        try interleaveUnsigned(semantic, evidence.unsigned_cells, unsigned_locals.items, unsigned_start, unsigned_end, unsigned_local_start, footprint, scratch);
    var domain: Domain = .{
        .arena = scratch,
        .semantic = semantic,
        .body = body,
        .context = context,
        .bindings = bindings,
        .result_prefix_slots = evidence.result_prefix_slots,
        .footprint = footprint,
        .unsigned_cells = evidence.unsigned_cells,
        .opaque_unsigned_inputs = evidence.opaque_unsigned_inputs,
        .opaque_unsigned_reads = evidence.opaque_unsigned_reads,
        .fresh_unsigned_result = evidence.fresh_unsigned_result,
        .opaque_outputs = evidence.opaque_outputs,
        .unsigned_start = unsigned_start,
        .unsigned_order = unsigned_order,
        .unsigned_locals = unsigned_locals.items,
        .unsigned_local_start = unsigned_local_start,
        .calls = calls,
        .procedure_summaries = evidence.procedure_summaries,
        .references = evidence.references,
        .exact_referents = evidence.exact_referents,
        .custody = custody.items,
        .custody_origins = origins.items,
        .track_owner_fields = evidence.track_owner_fields,
        .explicit_custody_origins = evidence.custody_origins.len,
        .choice_payloads = choice_payloads.items,
        .explicit_choice_payloads = evidence.choice_payloads.len,
        .case_owners = case_owners.items,
        .plain_payloads = plain_payloads.items,
        .local_owners = local_owners,
        .local_start = frame_prefix_width,
        .scalar_start = scalar_start,
        .scalar_locals = scalar_locals.items,
        .custody_observations = observations.items,
        .opaque_retention = evidence.opaque_retention,
        .relocations = evidence.relocations,
        .value_observations = evidence.value_observations,
        .runtime_proof_start = runtime_proof_start,
        .storage_authorizations = storage_authorizations.items,
        .observed_backings = evidence.observed_backings,
        .reservation_checks = reservation_checks.items,
        .authority = evidence.authority,
        .virtual_handles = evidence.virtual_handles,
        .virtual_methods = evidence.virtual_methods,
    };
    try domain.validateEvidence();
    if (evidence.custody_origins.len != 0 and
        (evidence.virtual_methods.len != 0 or evidence.opaque_retention.len != 0 or
            evidence.relocations.len != 0))
        return error.UnrepresentedObservation;
    var entry: Product = .{};
    // Every private cell starts clear, including local proof coordinates.
    // Use logical order to leave interleaved public inputs unconstrained.
    for (unsigned_order[unsigned_end..]) |slot| {
        const scope = footprint[@intFromEnum(slot)..][0..1];
        const clear = try decision.Relation.fromTransformer(.{
            .writes = &.{.{ .slot = slot, .value = .no }},
        }, scope, context);
        try entry.append(.{ .footprint = scope, .relation = clear }, context, domain.arena);
    }
    const fresh_result = if (evidence.fresh_result) |binding| blk: {
        for (evidence.choice_payloads) |candidate| {
            if (candidate.binding == binding) break :blk candidate;
        }
        return error.InvalidEvidenceCoordinate;
    } else null;
    if (fresh_result) |payload| {
        if (@intFromEnum(payload.initialized) >= @intFromEnum(payload.occupied)) return error.InvalidEvidenceCoordinate;
        entry = try domain.apply(entry, .yes, &.{
            .{ .slot = try domain.coordinate(payload.binding), .value = .no },
            .{ .slot = payload.initialized, .value = .no },
            .{ .slot = payload.occupied, .value = .no },
        });
        for (domain.originClasses(payload.binding)) |origin|
            entry = try domain.apply(entry, .yes, &.{.{ .slot = origin, .value = .no }});
    }
    const owner_result_slot = if (evidence.fresh_owner_result) |binding| blk: {
        if (std.mem.indexOfScalar(graph.GlobalBindingId, custody.items, binding) == null)
            return error.InvalidEvidenceCoordinate;
        const slot = try domain.coordinate(binding);
        entry = try domain.apply(entry, .yes, &.{.{ .slot = slot, .value = .no }});
        for (domain.originClasses(binding)) |origin|
            entry = try domain.apply(entry, .yes, &.{.{ .slot = origin, .value = .no }});
        break :blk slot;
    } else null;
    const unsigned_result_slot = if (evidence.fresh_unsigned_result) |binding| blk: {
        if (!opaqueResultType(semantic, semantic.binding(binding).ty)) return error.InvalidEvidenceCoordinate;
        const slot = try domain.coordinate(binding);
        entry = try domain.apply(entry, .yes, &.{.{ .slot = slot, .value = .no }});
        break :blk slot;
    } else null;
    for (evidence.opaque_outputs) |binding| {
        entry = try domain.apply(entry, .yes, &.{.{ .slot = try domain.coordinate(binding), .value = .no }});
    }
    const solve_stats = try flow.solve(Domain, allocator, headers, entry, domain, cancellation);
    var normal = headers[flow.normal_exit];
    var explicit = if (flow.return_exit) |exit| headers[exit] else null;
    var exit_ready: decision.Formula = .yes;
    if (fresh_result) |payload| exit_ready = try domain.choiceResultReady(payload);
    if (owner_result_slot) |slot| exit_ready = try context.select(try context.variable(slot), exit_ready, .no);
    if (unsigned_result_slot) |slot| exit_ready = try context.select(try context.variable(slot), exit_ready, .no);
    for (evidence.opaque_outputs) |binding| {
        exit_ready = try context.select(try context.variable(try domain.coordinate(binding)), exit_ready, .no);
    }
    for (evidence.consumed_formals) |binding| {
        if (std.mem.indexOfScalar(graph.GlobalBindingId, evidence.custody, binding) == null)
            return error.InvalidEvidenceCoordinate;
        const occupied = try context.variable(try domain.coordinate(binding));
        exit_ready = try context.select(try domain.custodyVacant(binding, occupied), exit_ready, .no);
    }
    if (exit_ready != .yes) {
        if (normal) |fallthrough| normal = try domain.apply(fallthrough, exit_ready, &.{});
        if (explicit) |early| explicit = try domain.apply(early, exit_ready, &.{});
    }
    if (evidence.retain_local_observations) {
        if (normal) |fallthrough| normal = try domain.retainLiveReservationChecks(fallthrough);
        if (explicit) |early| explicit = try domain.retainLiveReservationChecks(early);
    }
    const returned = if (normal) |fallthrough|
        if (explicit) |early| try fallthrough.join(early, context, domain.arena) else fallthrough
    else
        explicit;
    var result = returned orelse try Product.fromRelation(.{}, &.{}, context, scratch);
    // Violations are observable on every reachable prefix, including
    // calls from which control never reaches the normal exit.
    for (headers) |header| {
        if (header) |reached| result.violates = try context.select(result.violates, .yes, reached.violates);
    }
    if (returned == null and result.violates == .no) return null;
    const result_width = if (evidence.retain_local_observations) width else unsigned_end;
    const mapping = if (!evidence.retain_local_observations and unsigned_locals.items.len != 0) blk: {
        const published = try scratch.alloc(?Slot, width);
        @memset(published, null);
        for (unsigned_order[0..result_width], 0..) |physical, logical|
            published[@intFromEnum(physical)] = @enumFromInt(logical);
        break :blk published;
    } else null;
    return .{
        .effect = if (mapping) |coordinates|
            try result.projectCoordinates(coordinates, context, arena)
        else
            try result.project(result_width, context, arena),
        .width = result_width,
        .solve_stats = solve_stats,
        .reservation_checks = if (evidence.retain_local_observations) try arena.dupe(ReservationCheck, reservation_checks.items) else &.{},
    };
}

const GroupMember = struct {
    function: graph.GlobalFunctionId,
    body: graph.GlobalBlockId,
    // The initial model exports every cell in a callee-local frame.
    // Null retains the shared, argument-free caller-frame convention.
    formals: ?[]const graph.GlobalBindingId = null,
    // When present, this is the last cell of the local frame.
    result: ?graph.GlobalBindingId = null,
    opaque_outputs: []const graph.GlobalBindingId = &.{},
    copied_bit_arguments: []const usize = &.{},
    exact_referents: []const graph.GlobalBindingId = &.{},
    custody: []const graph.GlobalBindingId = &.{},
    observed_referents: []const graph.GlobalBindingId = &.{},
    observed_fields: []const BorrowedField = &.{},

    fn observationCount(self: GroupMember) usize {
        return self.observed_referents.len + self.observed_fields.len;
    }

    /// Derive a frame for a supported direct-call signature. Mutable
    /// reference formals are exact, distinct referents at this boundary.
    /// Instantiation checks that the supplied caller coordinates are distinct.
    fn fromFunction(semantic: *const graph.GlobalSemanticGraph, id: graph.GlobalFunctionId, arena: std.mem.Allocator) !?GroupMember {
        const function = semantic.function(id);
        const body = function.body orelse return null;
        if (function.flags.is_once or function.flags.is_c_abi or function.safety_primitive != .none) return null;
        const inputs = function.input_bindings;
        const outputs = function.output_bindings;
        if (inputs.len != function.input.len or outputs.len != function.output.len) return null;
        const opaque_outputs = if (outputs.len > 1) semantic.binding_refs.items[outputs.start..][0..outputs.len] else &.{};
        for (opaque_outputs) |binding| {
            if (!untrackedUnsigned(semantic, semantic.binding(binding).ty)) return null;
        }
        const result = if (outputs.len == 1) semantic.binding_refs.items[outputs.start] else null;
        const result_ty = if (result) |binding| semantic.binding(binding).ty else null;
        const owns = if (result_ty) |ty| value_shape.owningChoiceVariant(semantic, ty) != null or isWholeOwner(semantic, ty) else false;
        const unsigned_result = if (result_ty) |ty| opaqueResultType(semantic, ty) else false;
        if (result_ty) |ty| {
            if (!owns and !unsigned_result and value_shape.plainBinaryChoice(semantic, ty) == null) return null;
        }
        const incoming = semantic.binding_refs.items[inputs.start..][0..inputs.len];
        var referents: std.ArrayList(graph.GlobalBindingId) = .empty;
        var observed: std.ArrayList(graph.GlobalBindingId) = .empty;
        var custody: std.ArrayList(graph.GlobalBindingId) = .empty;
        var copied_bit_arguments: std.ArrayList(usize) = .empty;
        for (incoming, 0..) |binding, ordinal| {
            const parameter = semantic.binding(binding);
            if (result == null and (parameter.mutability != .constant or parameter.deferred_initialization)) return null;
            const ty = parameter.ty;
            if (isSingleBit(semantic, ty)) {
                if (parameter.deferred_initialization) return null;
                try copied_bit_arguments.append(arena, ordinal);
                continue;
            }
            if (opaqueResultType(semantic, ty)) {
                if (parameter.mutability != .constant or parameter.deferred_initialization) return null;
                continue;
            }
            const shape = value_shape.describe(semantic, ty);
            if (shape == .reference) {
                if (parameter.mutability != .constant or parameter.deferred_initialization) return null;
                if (shape.reference.mutability == .read_write and isSingleBit(semantic, shape.reference.child)) {
                    try referents.append(arena, binding);
                } else {
                    // A mutable handle can satisfy an observation-only
                    // interface. Its frame still cannot write the referent.
                    try observed.append(arena, binding);
                }
                continue;
            }
            if (shape == .virtual and parameter.mutability == .constant and !parameter.deferred_initialization) {
                try observed.append(arena, binding);
                continue;
            }
            if (!isWholeOwner(semantic, ty) and !(owns and types.hasDestructor(semantic, ty))) return null;
            try custody.append(arena, binding);
        }
        // This frame places opaque outputs directly after the input
        // bindings. Observed referents require an intervening region.
        if (opaque_outputs.len != 0 and observed.items.len != 0) return null;
        return .{
            .function = id,
            .body = body,
            .formals = if (result) |binding| try std.mem.concat(arena, graph.GlobalBindingId, &.{ incoming, &.{binding} }) else if (opaque_outputs.len != 0)
                try std.mem.concat(arena, graph.GlobalBindingId, &.{ incoming, opaque_outputs })
            else
                incoming,
            .result = result,
            .opaque_outputs = opaque_outputs,
            .copied_bit_arguments = copied_bit_arguments.items,
            .exact_referents = referents.items,
            .custody = custody.items,
            .observed_referents = observed.items,
        };
    }

    fn resultOriginWidth(self: GroupMember, semantic: *const graph.GlobalSemanticGraph) usize {
        const binding = self.result orelse return 0;
        if (self.resultStorage(semantic) == .plain) return 0;
        return ownerOriginWidth(semantic, semantic.binding(binding).ty);
    }

    fn resultStorage(self: GroupMember, semantic: *const graph.GlobalSemanticGraph) ResultStorage {
        const ty = semantic.binding(self.result orelse return .plain).ty;
        if (value_shape.owningChoiceVariant(semantic, ty)) |variant| return .{ .owning_choice = variant };
        return if (isWholeOwner(semantic, ty)) .owner else .plain;
    }
};

fn ownerOriginFields(semantic: *const graph.GlobalSemanticGraph, ty: graph.GlobalTypeId) ?graph.FieldRange {
    const record = if (value_shape.owningChoiceVariant(semantic, ty)) |variant|
        semantic.variants.items[@intFromEnum(variant)].payload_type.?
    else
        ty;
    if (types.isCUnion(semantic, record)) return null;
    return types.fields(semantic, record);
}

// The registered acquisition primitives and the supported transport
// operations carry authorization on native addresses of this type.
fn carriesAddressAuthorization(semantic: *const graph.GlobalSemanticGraph, ty: graph.GlobalTypeId) bool {
    return types.isBuiltin(semantic, ty, .UIntNative);
}

fn ownerOriginWidth(semantic: *const graph.GlobalSemanticGraph, ty: graph.GlobalTypeId) usize {
    var count: usize = 1;
    const fields = ownerOriginFields(semantic, ty) orelse return count;
    for (semantic.fields.items[fields.start..][0..fields.len]) |field|
        count += @intFromBool(carriesAddressAuthorization(semantic, field.ty));
    return count;
}

fn originCells(allocator: std.mem.Allocator, start: usize, count: usize) ![]Slot {
    const cells = try allocator.alloc(Slot, count);
    for (cells, start..) |*cell, index| cell.* = @enumFromInt(index);
    return cells;
}

fn isSingleBit(semantic: *const graph.GlobalSemanticGraph, ty: graph.GlobalTypeId) bool {
    if (types.isBuiltin(semantic, ty, .Bool)) return true;
    const variants = value_shape.plainBinaryChoice(semantic, ty) orelse return false;
    for (semantic.variants.items[variants.start..][0..variants.len]) |variant| {
        if (variant.payload_type != null) return false;
    }
    return true;
}

fn isWholeOwner(semantic: *const graph.GlobalSemanticGraph, ty: graph.GlobalTypeId) bool {
    return types.hasDestructor(semantic, ty) and types.variants(semantic, ty) == null and
        value_shape.describe(semantic, ty) != .reference;
}

fn forwardedReferenceOperand(semantic: *const graph.GlobalSemanticGraph, value: graph.GlobalNodeId) graph.GlobalNodeId {
    var operand = value;
    while (resultCall(semantic, operand)) |call| {
        operand = readReferenceBase(semantic, operand) orelse
            @import("../global/lexical_storage.zig").unaryForwardedArgument(semantic, call) orelse break;
    }
    return operand;
}

const CallResult = struct {
    call: DirectCall,
    field: ?u32 = null,
};

fn callResult(semantic: *const graph.GlobalSemanticGraph, rhs: graph.GlobalNodeId) ?CallResult {
    const node = semantic.node(rhs).content;
    if (node == .function_call) return .{ .call = node.function_call };
    if (node != .struct_field_access) return null;
    const field = node.struct_field_access;
    const base = semantic.node(field.value).content;
    if (base != .function_call) return null;
    return .{ .call = base.function_call, .field = field.field_index };
}

fn projectedCall(semantic: *const graph.GlobalSemanticGraph, rhs: graph.GlobalNodeId) ?DirectCall {
    return (callResult(semantic, rhs) orelse return null).call;
}

fn resultCall(semantic: *const graph.GlobalSemanticGraph, rhs: graph.GlobalNodeId) ?DirectCall {
    const selected = callResult(semantic, rhs) orelse return null;
    if (selected.field) |field| if (field != 0) return null;
    return selected.call;
}

const StorageAuthorization = struct {
    binding: graph.GlobalBindingId,
    live: Slot,
    available: Slot,
};

fn producesStorageAuthorization(semantic: *const graph.GlobalSemanticGraph, call: @FieldType(graph.Node.Content, "function_call")) bool {
    if (call.callee_value != null or @intFromEnum(call.callee) >= semantic.functions.items.len) return false;
    return @import("../primitives/registry.zig").forPrimitive(semantic.function(call.callee).safety_primitive).value == .raw_storage;
}

fn emptyDestructor(semantic: *const graph.GlobalSemanticGraph, id: graph.GlobalFunctionId) bool {
    const callee = semantic.function(id);
    if (!callee.flags.is_deinit or callee.flags.is_once or callee.flags.is_c_abi or
        callee.input.len != 1 or callee.output.len != 0) return false;
    const formal = semantic.fields.items[callee.input.start];
    if (!std.mem.eql(u8, semantic.text(formal.name), "self")) return false;
    const ty = semantic.semanticType(formal.ty);
    if (ty != .pointer or ty.pointer.mutability != .read_write) return false;
    const body = semantic.blocks.items[@intFromEnum(callee.body orelse return false)];
    if (body.nodes.len == 0) return body.ret_val == null;
    const implementation = semantic.function(forwardedReceiver(semantic, callee, body) orelse return false);
    const implementation_body = semantic.blocks.items[@intFromEnum(implementation.body orelse return false)];
    return implementation_body.nodes.len == 0 and implementation_body.ret_val == null;
}

fn forwardedReceiver(semantic: *const graph.GlobalSemanticGraph, function: graph.Function, body: graph.Block) ?graph.GlobalFunctionId {
    if (body.nodes.len != 1 or function.input.len != 1 or function.input_bindings.len != 1) return null;
    const statement = semantic.node_refs.items[body.nodes.start];
    if (body.ret_val != null and body.ret_val != statement) return null;
    const node = semantic.node(statement).content;
    if (node != .function_call or node.function_call.callee_value != null) return null;
    const call = node.function_call;
    const callee = semantic.function(call.callee);
    if (callee.flags.is_once or callee.output.len != 0 or callee.input.len != 1) return null;
    const arguments = semantic.node(call.input).content;
    if (arguments != .struct_value_literal or arguments.struct_value_literal.fields.len != 1 or
        arguments.struct_value_literal.assumed_fields.len != 0) return null;
    const actual = semantic.value_fields.items[arguments.struct_value_literal.fields.start];
    const formal = semantic.fields.items[callee.input.start];
    if (!std.mem.eql(u8, semantic.text(actual.name), semantic.text(formal.name))) return null;
    const receiver = semantic.binding_refs.items[function.input_bindings.start];
    const argument = semantic.node(actual.value).content;
    if (argument != .binding_use or argument.binding_use != receiver) return null;
    return call.callee;
}

/// Fresh literal values create a local owner without changing external storage.
fn isClosedPreparation(semantic: *const graph.GlobalSemanticGraph, id: graph.GlobalNodeId) bool {
    switch (semantic.node(id).content) {
        .int_literal => return true,
        .struct_value_literal => |record| {
            if (record.assumed_fields.len != 0) return false;
            for (semantic.value_fields.items[record.fields.start..][0..record.fields.len]) |field| {
                if (!isClosedPreparation(semantic, field.value)) return false;
            }
            return true;
        },
        else => return false,
    }
}

fn statementCallee(semantic: *const graph.GlobalSemanticGraph, action: flow_mod.Flow.Block.Action) ?graph.GlobalFunctionId {
    const call = statementCall(semantic, action) orelse return null;
    return call.callee;
}

fn statementCall(semantic: *const graph.GlobalSemanticGraph, action: flow_mod.Flow.Block.Action) ?@FieldType(graph.Node.Content, "function_call") {
    if (action != .statement) return null;
    const call = switch (semantic.node(action.statement).content) {
        .function_call => |call| call,
        .assignment => |assignment| projectedCall(semantic, assignment.value) orelse return null,
        .binding_declaration => |binding| projectedCall(semantic, semantic.binding(binding).initialization orelse return null) orelse return null,
        else => return null,
    };
    return if (call.callee_value == null) call else null;
}

const DirectCall = @FieldType(graph.Node.Content, "function_call");

fn comparisonCalls(semantic: *const graph.GlobalSemanticGraph, expression: graph.GlobalNodeId) [2]?DirectCall {
    const node = semantic.node(expression).content;
    if (node != .comparison) return .{ null, null };
    return .{ projectedCall(semantic, node.comparison.left), projectedCall(semantic, node.comparison.right) };
}

fn actionCalls(semantic: *const graph.GlobalSemanticGraph, action: flow_mod.Flow.Block.Action) [2]?DirectCall {
    return switch (action) {
        .condition => |condition| if (condition.choice_test == null)
            comparisonCalls(semantic, condition.expression)
        else
            .{ null, null },
        else => .{ statementCall(semantic, action), null },
    };
}

/// Solve recursive equations over products in each member's own frame.
/// As with inferProduct, the supplied arena owns the returned factors.
fn inferSummaryGroup(
    semantic: *const graph.GlobalSemanticGraph,
    bindings: []const graph.GlobalBindingId,
    members: []const GroupMember,
    results: []ResolvedCall,
    context: *decision.Context,
    arena: std.mem.Allocator,
    cancellation: Cancellation,
) !void {
    var workspace = std.heap.ArenaAllocator.init(context.allocator);
    defer workspace.deinit();
    var procedures: ProcedureSummaries = .{
        .semantic = semantic,
        .context = context,
        .arena = workspace.allocator(),
        .cancellation = cancellation,
    };
    defer procedures.deinit();
    try inferSummaryGroupWithSession(&procedures, bindings, members, results, arena);
}

fn inferSummaryGroupWithSession(
    procedures: *ProcedureSummaries,
    bindings: []const graph.GlobalBindingId,
    members: []const GroupMember,
    results: []ResolvedCall,
    arena: std.mem.Allocator,
) !void {
    const semantic = procedures.semantic;
    const context = procedures.context;
    const cancellation = procedures.cancellation;
    if (members.len != results.len) return error.InvalidRecursiveGroup;
    const allocator = context.allocator;
    const Lists = std.ArrayList(usize);
    const callers = try allocator.alloc(Lists, members.len);
    defer allocator.free(callers);
    const dependencies = try allocator.alloc(Lists, members.len);
    defer allocator.free(dependencies);
    @memset(callers, .empty);
    @memset(dependencies, .empty);
    defer for (callers, dependencies) |*uses, *deps| {
        uses.deinit(allocator);
        deps.deinit(allocator);
    };
    var indices: std.AutoHashMapUnmanaged(graph.GlobalFunctionId, usize) = .empty;
    defer indices.deinit(allocator);
    for (members, 0..) |member, index| {
        if (member.result) |result| {
            const cells = member.formals orelse return error.InvalidRecursiveGroup;
            if (cells.len == 0 or cells[cells.len - 1] != result) return error.InvalidRecursiveGroup;
        }
        const slot = try indices.getOrPut(allocator, member.function);
        if (slot.found_existing) return error.InvalidRecursiveGroup;
        slot.value_ptr.* = index;
    }
    const flows = try allocator.alloc(flow_mod.Flow, members.len);
    defer allocator.free(flows);
    var lowered: usize = 0;
    defer for (flows[0..lowered]) |flow| flow.deinit(allocator);
    for (members, flows, 0..) |member, *flow, caller| {
        try cancellation.check();
        flow.* = try flow_mod.Flow.lower(allocator, semantic, member.body);
        lowered += 1;
        for (flow.blocks) |block| {
            for (actionCalls(semantic, block.action)) |maybe_call| {
                const call = maybe_call orelse continue;
                if (call.callee_value != null) continue;
                const callee = indices.get(call.callee) orelse continue;
                const uses = &callers[callee];
                if (uses.items.len != 0 and uses.items[uses.items.len - 1] == caller) continue;
                try uses.append(allocator, caller);
                try dependencies[caller].append(allocator, callee);
            }
        }
    }
    var workspace = std.heap.ArenaAllocator.init(allocator);
    defer workspace.deinit();
    const work = workspace.allocator();
    const recipes = results;
    for (members, recipes) |member, *recipe| {
        const formals = member.formals orelse &.{};
        const arity = formals.len - @intFromBool(member.result != null) - member.opaque_outputs.len;
        if (member.observationCount() != 0 and member.formals == null) return error.InvalidRecursiveGroup;
        const observations = try arena.alloc(ResolvedCall.Observation, member.observationCount());
        for (member.observed_referents, observations[0..member.observed_referents.len]) |binding, *observation| {
            const ordinal = std.mem.indexOfScalar(graph.GlobalBindingId, formals[0..arity], binding) orelse return error.InvalidRecursiveGroup;
            observation.* = .{ .argument = ordinal, .read_only = true };
        }
        for (member.observed_fields, observations[member.observed_referents.len..]) |projection, *observation| {
            const ordinal = std.mem.indexOfScalar(graph.GlobalBindingId, formals[0..arity], projection.binding) orelse return error.InvalidRecursiveGroup;
            observation.* = .{ .argument = ordinal, .field = projection.field, .read_only = true, .stored_reference = projection.stored, .initialized = !projection.stored };
        }
        const owning = try arena.alloc(usize, member.custody.len);
        for (member.custody, owning, 0..) |binding, *ordinal, index| {
            ordinal.* = std.mem.indexOfScalar(graph.GlobalBindingId, formals[0..arity], binding) orelse return error.InvalidRecursiveGroup;
            if (std.mem.indexOfScalar(usize, owning[0..index], ordinal.*) != null) return error.InvalidRecursiveGroup;
        }
        const offsets = try arena.alloc(usize, member.custody.len + 1);
        offsets[0] = 0;
        for (member.custody, 0..) |binding, index| {
            offsets[index + 1] = offsets[index] + ownerOriginWidth(semantic, semantic.binding(binding).ty);
        }
        var untracked_scalar_arguments: std.ArrayList(usize) = .empty;
        for (formals[0..arity], 0..) |binding, index| {
            if (std.mem.indexOfScalar(usize, owning, index) != null) continue;
            if (opaqueResultType(semantic, semantic.binding(binding).ty))
                try untracked_scalar_arguments.append(arena, index);
        }
        recipe.* = .{
            .callee = member.function,
            .effect = .{},
            .copied_bit_arguments = member.copied_bit_arguments,
            .untracked_scalar_arguments = untracked_scalar_arguments.items,
            .owning_arguments = owning,
            .observations = observations,
            .formal_count = if (member.formals != null) arity else null,
            .result_type = if (member.result) |result| semantic.binding(result).ty else null,
            .result_storage = member.resultStorage(semantic),
            .opaque_outputs = member.opaque_outputs,
            .result_origin_count = member.resultOriginWidth(semantic),
            .argument_origin_offsets = offsets,
        };
    }
    const call_frames = try work.alloc([]ResolvedCall, members.len);
    for (dependencies, call_frames) |deps, *frame| {
        frame.* = try work.alloc(ResolvedCall, deps.items.len);
        for (deps.items, frame.*) |callee, *call| call.* = recipes[callee];
    }

    var candidates = std.heap.ArenaAllocator.init(allocator);
    defer candidates.deinit();
    const summaries = try work.alloc(std.heap.ArenaAllocator, members.len);
    for (summaries) |*summary| summary.* = std.heap.ArenaAllocator.init(allocator);
    defer for (summaries) |*summary| summary.deinit();

    const Evaluator = struct {
        graph_ref: *const graph.GlobalSemanticGraph,
        ordered_bindings: []const graph.GlobalBindingId,
        group: []const GroupMember,
        deps: []const Lists,
        call_frames: []const []ResolvedCall,
        recipes: []const ResolvedCall,
        flows: []const flow_mod.Flow,
        decision_context: *decision.Context,
        token: Cancellation,
        candidates: *std.heap.ArenaAllocator,
        summaries: []std.heap.ArenaAllocator,
        procedures: *ProcedureSummaries,
        initial: Product,

        pub fn bottom(self: @This()) error{}!Product {
            return self.initial;
        }

        pub fn covers(self: @This(), old: Product, next: Product) !bool {
            return old.covers(next, self.decision_context);
        }

        pub fn retain(self: @This(), index: usize, next: Product) !Product {
            const storage = &self.summaries[index];
            _ = storage.reset(.free_all);
            const width = (try self.recipes[index].layout(self.graph_ref, self.ordered_bindings.len)).width;
            return next.project(width, self.decision_context, storage.allocator());
        }

        pub fn evaluate(self: @This(), index: usize, current: []const Product) !Product {
            _ = self.candidates.reset(.retain_capacity);
            const calls = self.call_frames[index];
            for (self.deps[index].items, calls) |callee, *call| call.effect = current[callee];
            const member = self.group[index];
            var result_payload: Evidence.ChoicePayload = undefined;
            var frame = std.heap.ArenaAllocator.init(self.decision_context.allocator);
            defer frame.deinit();
            const frame_allocator = frame.allocator();
            var origins: std.ArrayList(Evidence.CustodyOrigins) = .empty;
            const formals = member.formals orelse self.ordered_bindings;
            const scalar_arguments = self.recipes[index].untracked_scalar_arguments;
            const opaque_inputs = try frame_allocator.alloc(graph.GlobalBindingId, scalar_arguments.len);
            for (scalar_arguments, opaque_inputs) |ordinal, *input| input.* = formals[ordinal];
            const recipe = self.recipes[index];
            const layout = try recipe.layout(self.graph_ref, self.ordered_bindings.len);
            const backings = try frame_allocator.alloc(Evidence.ObservedBacking, recipe.observations.len);
            const arity = recipe.formal_count orelse 0;
            var cell = arity;
            for (recipe.observations, backings) |observation, *backing| {
                backing.* = .{
                    .binding = formals[observation.argument],
                    .live = @enumFromInt(cell),
                    .field = observation.field,
                    .initialized = if (observation.initialized) @enumFromInt(cell + 1) else null,
                    .stored_reference = observation.stored_reference,
                    .read_only_projection = observation.read_only and observation.initialized,
                };
                cell += observation.width();
            }
            const observation_width = cell - arity;
            var evidence: Evidence = .{
                .procedure_summaries = self.procedures,
                .result_prefix_slots = if (member.result != null) observation_width else 0,
                .extra_slots = observation_width,
                .observed_backings = backings,
                .exact_referents = member.exact_referents,
                .custody = member.custody,
                .track_owner_fields = true,
                .consumed_formals = member.custody,
                .opaque_unsigned_inputs = opaque_inputs,
                .opaque_outputs = recipe.opaque_outputs,
                .opaque_unsigned_reads = opaque_inputs.len != 0 or backings.len != 0 or member.custody.len != 0 or
                    (member.formals != null and member.result == null),
                .fresh_unsigned_result = if (self.recipes[index].result_type) |ty|
                    if (opaqueResultType(self.graph_ref, ty)) member.result else null
                else
                    null,
            };
            evidence.opaque_unsigned_reads = evidence.opaque_unsigned_reads or evidence.fresh_unsigned_result != null;
            if (recipe.result_storage == .owning_choice) {
                const variant = recipe.result_storage.owning_choice;
                const width = layout.result_start + 1;
                result_payload = .{
                    .binding = member.result.?,
                    .variant = variant,
                    .initialized = @enumFromInt(width),
                    .occupied = @enumFromInt(width + 1),
                };
                evidence.extra_slots += 2 + recipe.result_origin_count;
                evidence.choice_payloads = &.{result_payload};
                evidence.fresh_result = member.result;
                try origins.append(frame_allocator, .{
                    .binding = member.result.?,
                    .classes = try originCells(frame_allocator, width + 2, recipe.result_origin_count),
                });
            }
            if (recipe.result_storage == .owner) {
                const binding = member.result.?;
                evidence.custody = try std.mem.concat(frame_allocator, graph.GlobalBindingId, &.{ member.custody, &.{binding} });
                evidence.fresh_owner_result = binding;
                evidence.extra_slots += recipe.result_origin_count;
                try origins.append(frame_allocator, .{
                    .binding = binding,
                    .classes = try originCells(frame_allocator, layout.result_start + 1, recipe.result_origin_count),
                });
            }
            const first_origin = layout.origins_start;
            for (member.custody, 0..) |binding, ordinal| {
                const start = recipe.argument_origin_offsets[ordinal];
                const end = recipe.argument_origin_offsets[ordinal + 1];
                try origins.append(frame_allocator, .{
                    .binding = binding,
                    .classes = try originCells(frame_allocator, first_origin + start, end - start),
                });
            }
            evidence.extra_slots += recipe.argument_origin_offsets[member.custody.len];
            evidence.custody_origins = origins.items;
            const inferred = (try inferProductFlow(
                self.graph_ref,
                member.body,
                self.flows[index],
                member.formals orelse self.ordered_bindings,
                calls,
                evidence,
                self.decision_context,
                self.candidates.allocator(),
                self.token,
            )) orelse return self.initial;
            return recipe.projectCopiedArguments(inferred.effect, self.graph_ref, self.decision_context, self.candidates.allocator());
        }
    };
    const current = try work.alloc(Product, members.len);
    const initial = try Product.fromRelation(.{}, &.{}, context, work);
    try @import("recursive_transformer.zig").solveWorklist(callers, current, allocator, cancellation, Evaluator{
        .graph_ref = semantic,
        .ordered_bindings = bindings,
        .group = members,
        .deps = dependencies,
        .call_frames = call_frames,
        .recipes = recipes,
        .flows = flows,
        .decision_context = context,
        .token = cancellation,
        .candidates = &candidates,
        .summaries = summaries,
        .procedures = procedures,
        .initial = initial,
    });
    for (current, results) |product, *summary| {
        const layout = try summary.layout(semantic, bindings.len);
        const effect = try product.project(layout.width, context, arena);
        var cell = summary.formal_count orelse 0;
        for (summary.observations) |observation| {
            if (try effect.referencesCell(@enumFromInt(observation.argument), context, allocator) or
                !try effect.preservesCell(@enumFromInt(cell), context) or
                (observation.initialized and !try effect.preservesCell(@enumFromInt(cell + 1), context)))
                return error.UnresolvedReferenceTarget;
            cell += observation.width();
        }
        summary.effect = effect;
    }
}

pub const BorrowedField = struct { binding: graph.GlobalBindingId, field: u32, stored: bool = true };

fn collectLocalStoredObservations(
    semantic: *const graph.GlobalSemanticGraph,
    action: flow_mod.Flow.Block.Action,
    calls: [2]?DirectCall,
    observed: []const graph.GlobalBindingId,
    fields: *std.ArrayList(BorrowedField),
    arena: std.mem.Allocator,
) !void {
    if (action == .statement) {
        const statement = semantic.node(action.statement).content;
        if (statement == .binding_declaration) {
            const local = semantic.binding(statement.binding_declaration);
            if (local.mutability == .constant) {
                if (local.initialization) |initializer|
                    try collectStoredObservation(semantic, initializer, observed, fields, arena);
            }
        }
    }
    for (calls) |maybe_call| {
        const call = maybe_call orelse continue;
        if (call.callee_value != null) continue;
        const input = semantic.node(call.input).content;
        if (input != .struct_value_literal) continue;
        const values = input.struct_value_literal.fields;
        for (semantic.value_fields.items[values.start..][0..values.len]) |field| {
            try collectStoredObservation(semantic, field.value, observed, fields, arena);
            const ty = semantic.semanticType(semantic.node(field.value).ty orelse continue);
            if (ty != .pointer or ty.pointer.mutability != .read_only) continue;
            var projection = borrowedField(semantic, field.value) orelse continue;
            if (std.mem.indexOfScalar(graph.GlobalBindingId, observed, projection.binding) == null) continue;
            projection.stored = false;
            try appendStoredObservation(fields, projection, arena);
        }
    }
}

fn collectStoredObservation(semantic: *const graph.GlobalSemanticGraph, value: graph.GlobalNodeId, observed: []const graph.GlobalBindingId, fields: *std.ArrayList(BorrowedField), arena: std.mem.Allocator) !void {
    const projection = storedReferenceField(semantic, value) orelse return;
    if (std.mem.indexOfScalar(graph.GlobalBindingId, observed, projection.binding) == null) return;
    try appendStoredObservation(fields, projection, arena);
}

fn appendStoredObservation(fields: *std.ArrayList(BorrowedField), projection: BorrowedField, allocator: std.mem.Allocator) !void {
    for (fields.items) |existing| {
        if (existing.binding == projection.binding and existing.field == projection.field and existing.stored == projection.stored) return;
    }
    try fields.append(allocator, projection);
}

fn projectedReferentField(semantic: *const graph.GlobalSemanticGraph, expression: graph.GlobalNodeId) ?BorrowedField {
    const node = semantic.node(expression);
    if (node.content != .struct_field_access) return null;
    const field = node.content.struct_field_access;
    const base = semantic.node(field.value).content;
    if (base != .dereference) return null;
    const pointer = semantic.node(forwardedReferenceOperand(semantic, base.dereference.pointer)).content;
    if (pointer != .binding_use) return null;
    const reference = value_shape.describe(semantic, semantic.binding(pointer.binding_use).ty);
    if (reference != .reference or types.isCUnion(semantic, reference.reference.child)) return null;
    const field_ty = value_shape.projectedType(semantic, reference.reference.child, .{ .field = field.field_index }) orelse return null;
    if (!types.equal(semantic, field_ty, node.ty orelse return null)) return null;
    return .{ .binding = pointer.binding_use, .field = field.field_index };
}

fn storedReferenceField(semantic: *const graph.GlobalSemanticGraph, expression: graph.GlobalNodeId) ?BorrowedField {
    if (value_shape.describe(semantic, semantic.node(expression).ty orelse return null) != .reference) return null;
    return projectedReferentField(semantic, forwardedReferenceOperand(semantic, expression));
}

/// Resolve a direct field address relative to the reference it traverses.
pub fn borrowedField(semantic: *const graph.GlobalSemanticGraph, expression: graph.GlobalNodeId) ?BorrowedField {
    const address = semantic.node(expression).content;
    if (address != .address_of) return null;
    const field = projectedReferentField(semantic, address.address_of) orelse return null;
    if (semantic.binding(field.binding).mutability != .constant) return null;
    return field;
}

fn slotInitializer(semantic: *const graph.GlobalSemanticGraph, body: graph.GlobalBlockId, consumer: graph.GlobalNodeId, value: graph.GlobalNodeId) graph.GlobalNodeId {
    const node = semantic.node(value).content;
    if (node != .binding_use) return value;
    return @import("lexical_forwarding.zig").initializerBeforeUse(semantic, body, consumer, node.binding_use) orelse value;
}

pub const CheckedByteRange = struct {
    address: graph.GlobalNodeId,
    length: graph.GlobalNodeId,
};

pub const CheckedOperands = union(enum) {
    byte_ranges: [2]CheckedByteRange,
    allocations: [2]graph.GlobalNodeId,
};

/// Describe the evaluated operands of a registered normal-return fact.
/// Checked and assumed facts use the same operand binding.
pub fn checkedOperands(semantic: *const graph.GlobalSemanticGraph, statement: graph.GlobalNodeId) ?CheckedOperands {
    const node = semantic.node(statement).content;
    if (node != .function_call or node.function_call.callee_value != null) return null;
    const call = node.function_call;
    if (@intFromEnum(call.callee) >= semantic.functions.items.len) return null;
    const callee = semantic.function(call.callee);
    const registry = @import("../primitives/registry.zig");
    const check = registry.forPrimitive(callee.safety_primitive).normal_return_fact orelse return null;
    const arguments = explicitCallArguments(semantic, call, callee.input.len) orelse return null;
    return switch (check) {
        .disjoint_byte_ranges => |roles| blk: {
            var result: [2]CheckedByteRange = undefined;
            for (roles, &result) |range, *out| {
                if (range.address_input >= arguments.len or range.length_input >= arguments.len) return null;
                out.* = .{ .address = arguments[range.address_input].value, .length = arguments[range.length_input].value };
            }
            break :blk .{ .byte_ranges = result };
        },
        .disjoint_allocations => |roles| blk: {
            var result: [2]graph.GlobalNodeId = undefined;
            for (roles, &result) |role, *out| {
                if (role >= arguments.len) return null;
                out.* = arguments[role].value;
            }
            break :blk .{ .allocations = result };
        },
    };
}

pub fn checkedByteRanges(semantic: *const graph.GlobalSemanticGraph, statement: graph.GlobalNodeId) ?[2]CheckedByteRange {
    const operands = checkedOperands(semantic, statement) orelse return null;
    return if (operands == .byte_ranges) operands.byte_ranges else null;
}

pub const EstablishedSlot = struct {
    allocation: graph.GlobalNodeId,
    anchor: ?graph.GlobalNodeId = null,
    raw_slot: graph.GlobalNodeId,
    evaluation: graph.GlobalNodeId,
    index: ?graph.GlobalNodeId = null,
    /// No other statement can execute between acquisition and use.
    uninterrupted: bool,
};

/// Recover the index validated by a registered checked allocation-slot
/// establishment. The allocation reference must be the same stable
/// binding used by the consumer. The result is a value identity fact,
/// independent of whether the resulting observation is still live.
pub fn establishedSlot(
    semantic: *const graph.GlobalSemanticGraph,
    body: graph.GlobalBlockId,
    consumer: graph.GlobalNodeId,
    pointer: graph.GlobalNodeId,
    allocation: graph.GlobalBindingId,
) ?EstablishedSlot {
    if (semantic.binding(allocation).mutability != .constant) return null;
    const result = slotAcquisition(semantic, body, consumer, pointer) orelse return null;
    const selected = semantic.node(result.allocation).content;
    if (selected != .binding_use or selected.binding_use != allocation) return null;
    if (!stableIndexExpression(semantic, result)) return null;
    return result;
}

fn stableIndexExpression(semantic: *const graph.GlobalSemanticGraph, witness: EstablishedSlot) bool {
    const snapshot = semantic.node(witness.index orelse return false).content;
    switch (snapshot) {
        .int_literal => {},
        .binding_use => |binding| if (semantic.binding(binding).mutability != .constant) return false,
        .struct_field_access => |field| {
            const base = semantic.node(field.value).content;
            if (base != .binding_use or semantic.binding(base.binding_use).mutability != .constant or
                semantic.semanticType(semantic.binding(base.binding_use).ty) == .pointer) return false;
        },
        else => return false,
    }
    return true;
}

fn evaluationAnchor(semantic: *const graph.GlobalSemanticGraph, body: graph.GlobalBlockId, consumer: graph.GlobalNodeId, value: graph.GlobalNodeId) ?graph.GlobalNodeId {
    const node = semantic.node(value).content;
    if (node != .binding_use) return consumer;
    const block = semantic.blocks.items[@intFromEnum(body)];
    for (semantic.node_refs.items[block.nodes.start..][0..block.nodes.len]) |id| {
        const statement = semantic.node(id).content;
        if (statement == .binding_declaration and statement.binding_declaration == node.binding_use)
            return id;
    }
    return null;
}

fn explicitCallArguments(semantic: *const graph.GlobalSemanticGraph, call: DirectCall, formal_count: usize) ?[]const graph.ValueField {
    const input = semantic.node(call.input).content;
    if (input != .struct_value_literal or input.struct_value_literal.assumed_fields.len != 0) return null;
    const fields = input.struct_value_literal.fields;
    if (fields.len != formal_count) return null;
    return semantic.value_fields.items[fields.start..][0..fields.len];
}

fn allocationSlotArguments(semantic: *const graph.GlobalSemanticGraph, initializer: graph.GlobalNodeId) ?[]const graph.ValueField {
    const call = resultCall(semantic, initializer) orelse return null;
    if (call.callee_value != null or @intFromEnum(call.callee) >= semantic.functions.items.len) return null;
    const callee = semantic.function(call.callee);
    const registry = @import("../primitives/registry.zig");
    if (registry.forPrimitive(callee.safety_primitive).value != .allocation_slot or callee.output.len != 1) return null;
    const arguments = explicitCallArguments(semantic, call, callee.input.len) orelse return null;
    return if (arguments.len > registry.AllocationSlotTransfer.index_input) arguments else null;
}

/// Identify the allocation and index operands of the checked primitive.
pub fn slotAcquisition(
    semantic: *const graph.GlobalSemanticGraph,
    body: graph.GlobalBlockId,
    consumer: graph.GlobalNodeId,
    pointer: graph.GlobalNodeId,
) ?EstablishedSlot {
    const operand = forwardedReferenceOperand(semantic, pointer);
    const initializer = slotInitializer(semantic, body, consumer, operand);
    const arguments = allocationSlotArguments(semantic, forwardedReferenceOperand(semantic, initializer)) orelse return null;
    const roles = @import("../primitives/registry.zig").AllocationSlotTransfer;
    const allocation = arguments[roles.backing_input].value;
    const index = arguments[roles.index_input].value;
    const evaluation = evaluationAnchor(semantic, body, consumer, operand) orelse return null;
    return .{
        .allocation = allocation,
        .anchor = arguments[roles.anchor_input].value,
        .raw_slot = arguments[roles.raw_slot_input].value,
        .index = checkedSlotIndex(semantic, body, evaluation, index),
        .evaluation = evaluation,
        .uninterrupted = evaluation == consumer or @import("lexical_forwarding.zig").consecutiveStatements(semantic, body, evaluation, consumer),
    };
}

fn checkedSlotIndex(semantic: *const graph.GlobalSemanticGraph, body: graph.GlobalBlockId, evaluation: graph.GlobalNodeId, index: graph.GlobalNodeId) ?graph.GlobalNodeId {
    const choice = semantic.node(slotInitializer(semantic, body, evaluation, index)).content;
    if (choice != .choice_literal) return null;
    const payload = semantic.node(choice.choice_literal.payload orelse return null).content;
    if (payload != .struct_value_literal or payload.struct_value_literal.assumed_fields.len != 0 or payload.struct_value_literal.fields.len != 1)
        return null;
    const result = semantic.value_fields.items[payload.struct_value_literal.fields.start].value;
    if (!types.isBuiltin(semantic, semantic.node(result).ty orelse return null, .UIntNative)) return null;
    return result;
}

/// Match a range check whose two extents contain the nonempty slots at
/// their evaluated starts. This is a value match, not a dominance proof.
pub fn checkedSlotRanges(
    semantic: *const graph.GlobalSemanticGraph,
    body: graph.GlobalBlockId,
    check: graph.GlobalNodeId,
    slots: [2]EstablishedSlot,
    element_type: graph.GlobalTypeId,
) bool {
    const size = types.sizeOf(semantic, element_type) catch return false;
    if (size == 0) return false;
    const ranges = checkedByteRanges(semantic, check) orelse return false;
    var checked_addresses: [2]graph.GlobalNodeId = undefined;
    for (ranges, slots, &checked_addresses) |range, slot, *checked| {
        const raw_type = semantic.node(slot.raw_slot).ty orelse return false;
        if (!@import("../global/c_abi.zig").isRawPointer(semantic, raw_type)) return false;
        const address = semantic.node(range.address).content;
        if (address != .struct_field_access or address.struct_field_access.field_index != 0) return false;
        checked.* = address.struct_field_access.value;
        const length = semantic.node(slotInitializer(semantic, body, check, range.length)).content;
        if (length != .int_literal or length.int_literal < size) return false;
    }
    const first = slots[0].raw_slot;
    const second = slots[1].raw_slot;
    return (sameImmutableValue(semantic, checked_addresses[0], first) and sameImmutableValue(semantic, checked_addresses[1], second)) or
        (sameImmutableValue(semantic, checked_addresses[0], second) and sameImmutableValue(semantic, checked_addresses[1], first));
}

fn sameImmutableValue(semantic: *const graph.GlobalSemanticGraph, a: graph.GlobalNodeId, b: graph.GlobalNodeId) bool {
    const left = semantic.node(a).content;
    const right = semantic.node(b).content;
    return switch (left) {
        .binding_use => |binding| right == .binding_use and right.binding_use == binding and
            semantic.binding(binding).mutability == .constant,
        .struct_field_access => |field| right == .struct_field_access and
            right.struct_field_access.field_index == field.field_index and
            sameImmutableValue(semantic, field.value, right.struct_field_access.value),
        else => false,
    };
}

fn localVirtualReceiver(semantic: *const graph.GlobalSemanticGraph, initializer: graph.GlobalNodeId, ty: graph.GlobalTypeId) ?graph.GlobalNodeId {
    const node = semantic.node(initializer).content;
    if (node != .virtualize) return null;
    const capture = semantic.virtualizes.items[@intFromEnum(node.virtualize)];
    if (capture.domains.len != 0 or !types.equal(semantic, ty, capture.virtual_type)) return null;
    return capture.value;
}

/// Read-only conversion preserves the observation of its evaluated
/// argument. Match the registered operation and its sole result field.
pub fn readReferenceBase(semantic: *const graph.GlobalSemanticGraph, expression: graph.GlobalNodeId) ?graph.GlobalNodeId {
    const call = resultCall(semantic, expression) orelse return null;
    if (call.callee_value != null or @intFromEnum(call.callee) >= semantic.functions.items.len) return null;
    const callee = semantic.function(call.callee);
    if (callee.safety_primitive != .read_reference or callee.output.len != 1 or callee.input.len != 1) return null;
    const arguments = explicitCallArguments(semantic, call, callee.input.len) orelse return null;
    const argument = arguments[0].value;
    const result_type = semantic.semanticType(semantic.node(expression).ty orelse return null);
    const argument_type = semantic.semanticType(semantic.node(argument).ty orelse return null);
    if (result_type != .pointer or result_type.pointer.mutability != .read_only or
        argument_type != .pointer or argument_type.pointer.mutability != .read_write or
        !types.equal(semantic, result_type.pointer.child, argument_type.pointer.child)) return null;
    return argument;
}

/// A fresh address has no saved observation to revalidate. Stored
/// reference values need separate temporal evidence before use here.
fn freshCustodyTarget(semantic: *const graph.GlobalSemanticGraph, custody: []const graph.GlobalBindingId, pointer: graph.GlobalNodeId) ?graph.GlobalBindingId {
    const node = semantic.node(forwardedReferenceOperand(semantic, pointer));
    const ty = semantic.semanticType(node.ty orelse return null);
    if (ty != .pointer or node.content != .address_of) return null;
    const addressed = semantic.node(node.content.address_of).content;
    if (addressed != .binding_use) return null;
    const binding = addressed.binding_use;
    if ((ty.pointer.mutability == .read_write and semantic.binding(binding).mutability == .constant) or
        std.mem.indexOfScalar(graph.GlobalBindingId, custody, binding) == null or
        !types.equal(semantic, semantic.binding(binding).ty, ty.pointer.child)) return null;
    return binding;
}

/// Assign physical coordinates by significance while keeping the
/// public coordinates in the same relative order for publication.
fn interleaveUnsigned(
    semantic: *const graph.GlobalSemanticGraph,
    public_cells: []const Evidence.UnsignedCell,
    locals: []const graph.GlobalBindingId,
    public_start: usize,
    public_end: usize,
    local_start: usize,
    footprint: []const Slot,
    allocator: std.mem.Allocator,
) ![]const Slot {
    const ordered = try allocator.dupe(Slot, footprint);
    const starts = try allocator.alloc(usize, locals.len);
    var end = local_start;
    for (locals, starts) |local, *start| {
        start.* = end;
        end += try unsignedWidth(semantic, semantic.binding(local).ty);
    }
    var public = public_start;
    var position = public_start;
    for (0..64) |bit| {
        for (public_cells) |cell| {
            if (bit >= try unsignedWidth(semantic, try unsignedCellType(semantic, cell))) continue;
            if (position == public_end) position = local_start;
            ordered[public] = footprint[position];
            position += 1;
            public += 1;
        }
        for (locals, starts) |local, start| {
            if (bit >= try unsignedWidth(semantic, semantic.binding(local).ty)) continue;
            if (position == public_end) position = local_start;
            ordered[start + bit] = footprint[position];
            position += 1;
        }
    }
    std.debug.assert(public == public_end and position == end);
    return ordered;
}

fn unsignedCellIndex(cells: []const Evidence.UnsignedCell, target: Evidence.UnsignedCell) ?usize {
    for (cells, 0..) |cell, index| {
        if (cell.binding == target.binding and cell.field == target.field) return index;
    }
    return null;
}

fn unsignedCellType(semantic: *const graph.GlobalSemanticGraph, cell: Evidence.UnsignedCell) !graph.GlobalTypeId {
    const ty = semantic.binding(cell.binding).ty;
    const field = cell.field orelse return ty;
    const base = semantic.semanticType(ty);
    const record = if (base == .pointer) base.pointer.child else ty;
    if (types.isCUnion(semantic, record)) return error.UnsupportedTransformerNode;
    return value_shape.projectedType(semantic, record, .{ .field = field }) orelse error.UnsupportedTransformerNode;
}

fn opaqueResultType(semantic: *const graph.GlobalSemanticGraph, ty: graph.GlobalTypeId) bool {
    return untrackedUnsigned(semantic, ty) or value_shape.isUnsignedRecord(semantic, ty);
}

fn untrackedUnsigned(semantic: *const graph.GlobalSemanticGraph, ty: graph.GlobalTypeId) bool {
    _ = unsignedWidth(semantic, ty) catch return false;
    return !types.hasDestructor(semantic, ty);
}

fn unsignedWidth(semantic: *const graph.GlobalSemanticGraph, id: graph.GlobalTypeId) !usize {
    const ty = semantic.semanticType(id);
    if (ty != .builtin) return error.UnsupportedTransformerNode;
    return switch (ty.builtin) {
        .UInt8 => 8,
        .UInt16 => 16,
        .UInt32 => 32,
        .UInt64 => 64,
        .UIntNative => @as(usize, semantic.target.pointerBytes()) * 8,
        else => error.UnsupportedTransformerNode,
    };
}

const CustodyObservation = struct {
    binding: graph.GlobalBindingId,
    target: graph.GlobalBindingId,
    live: Slot,
};

const Domain = struct {
    pub const State = Product;
    arena: std.mem.Allocator,
    semantic: *const graph.GlobalSemanticGraph,
    body: graph.GlobalBlockId,
    context: *decision.Context,
    bindings: []const graph.GlobalBindingId,
    result_prefix_slots: usize = 0,
    footprint: []const Slot,
    unsigned_cells: []const Evidence.UnsignedCell,
    opaque_unsigned_inputs: []const graph.GlobalBindingId,
    opaque_unsigned_reads: bool,
    fresh_unsigned_result: ?graph.GlobalBindingId = null,
    opaque_outputs: []const graph.GlobalBindingId = &.{},
    unsigned_start: usize,
    unsigned_order: []const Slot,
    unsigned_locals: []const graph.GlobalBindingId,
    unsigned_local_start: usize,
    calls: []const ResolvedCall,
    procedure_summaries: ?*ProcedureSummaries,
    references: []const ReferenceInput,
    exact_referents: []const graph.GlobalBindingId,
    custody: []const graph.GlobalBindingId,
    local_owners: []const graph.GlobalBindingId,
    local_start: usize,
    scalar_start: usize,
    scalar_locals: []const graph.GlobalBindingId,
    custody_observations: []const CustodyObservation,
    custody_origins: []const Evidence.CustodyOrigins,
    track_owner_fields: bool = false,
    explicit_custody_origins: usize,
    choice_payloads: []const Evidence.ChoicePayload,
    explicit_choice_payloads: usize,
    case_owners: []const graph.GlobalSwitchCaseId,
    plain_payloads: []const graph.GlobalBindingId,
    opaque_retention: []const Evidence.OpaqueRetention,
    relocations: []const Evidence.Relocation,
    value_observations: []const Evidence.ValueObservation,
    runtime_proof_start: usize,
    storage_authorizations: []const StorageAuthorization = &.{},
    observed_backings: []const Evidence.ObservedBacking,
    reservation_checks: []const ReservationCheck,

    authority: []const Evidence.Authority,
    virtual_handles: []const Evidence.VirtualHandle,
    virtual_methods: []const Evidence.VirtualMethod,

    fn validateEvidence(self: Domain) !void {
        for (self.value_observations, 0..) |observation, index| {
            const owner = for (self.custody) |binding| {
                if (try self.coordinate(binding) == observation.storage) break true;
            } else false;
            if (!owner) try self.validateDependencySlot(observation.storage);
            try self.validateIndependentEvidenceSlotExceptObservation(observation.live, &.{observation.storage});
            for (self.value_observations[0..index]) |previous| {
                if (previous.live == observation.live or previous.storage == observation.live or
                    previous.live == observation.storage) return error.InvalidEvidenceCoordinate;
            }
        }
        for (self.custody_origins, 0..) |origin, ordinal| {
            const choice_owner = for (self.choice_payloads) |choice| {
                if (choice.binding == origin.binding) break true;
            } else false;
            if (origin.classes.len == 0 or
                (!choice_owner and std.mem.indexOfScalar(graph.GlobalBindingId, self.custody, origin.binding) == null))
                return error.InvalidEvidenceCoordinate;
            for (self.custody_origins[0..ordinal]) |previous| {
                if (previous.binding == origin.binding) return error.InvalidEvidenceCoordinate;
            }
            for (origin.classes, 0..) |cell, index| {
                if (ordinal < self.explicit_custody_origins) try self.validateDependencySlot(cell);
                if (std.mem.indexOfScalar(Slot, origin.classes[0..index], cell) != null)
                    return error.InvalidEvidenceCoordinate;
                for (self.custody_origins[0..ordinal]) |previous| {
                    if (std.mem.indexOfScalar(Slot, previous.classes, cell) != null)
                        return error.InvalidEvidenceCoordinate;
                }
                for (self.observed_backings) |backing| {
                    if (backing.live == cell or backing.initialized == cell)
                        return error.InvalidEvidenceCoordinate;
                }
                for (self.choice_payloads) |choice| {
                    if (choice.initialized == cell or choice.occupied == cell)
                        return error.InvalidEvidenceCoordinate;
                }
            }
        }
        for (self.choice_payloads, 0..) |payload, index| {
            _ = try self.coordinate(payload.binding);
            if (index < self.explicit_choice_payloads) {
                try self.validateDependencySlot(payload.initialized);
                try self.validateDependencySlot(payload.occupied);
            }
            if (payload.initialized == payload.occupied) return error.InvalidEvidenceCoordinate;
            for (self.choice_payloads[0..index]) |other| {
                if (other.binding == payload.binding or
                    other.initialized == payload.initialized or other.initialized == payload.occupied or
                    other.occupied == payload.initialized or other.occupied == payload.occupied)
                    return error.InvalidEvidenceCoordinate;
            }
            const variants = types.variants(self.semantic, self.semantic.binding(payload.binding).ty) orelse return error.InvalidEvidenceCoordinate;
            if (variants.len != 2) return error.InvalidEvidenceCoordinate;
            _ = try variantBit(variants, payload.variant);
            for (self.semantic.variants.items[variants.start..][0..variants.len], variants.start..) |variant, ordinal| {
                if (ordinal == @intFromEnum(payload.variant)) {
                    if (variant.payload_type == null) return error.InvalidEvidenceCoordinate;
                } else if (variant.payload_type) |plain| {
                    if (!value_shape.isPlainValue(self.semantic, plain)) return error.InvalidEvidenceCoordinate;
                }
            }
        }
        for (self.observed_backings, 0..) |backing, index| {
            try self.validateDependencySlot(backing.live);
            if (backing.initialized) |slot| {
                try self.validateDependencySlot(slot);
                if (slot == backing.live or backing.field == null) return error.InvalidEvidenceCoordinate;
            }
            const shape = value_shape.describe(self.semantic, self.semantic.binding(backing.binding).ty);
            if (shape != .reference and shape != .virtual) return error.InvalidEvidenceCoordinate;
            if (backing.field) |field| {
                if (shape != .reference) return error.InvalidEvidenceCoordinate;
                const base = shape.reference.child;
                if (types.isCUnion(self.semantic, base)) return error.InvalidEvidenceCoordinate;
                const field_ty = value_shape.projectedType(self.semantic, base, .{ .field = field }) orelse
                    return error.InvalidEvidenceCoordinate;
                if (backing.stored_reference) {
                    if (value_shape.describe(self.semantic, field_ty) != .reference or backing.initialized != null)
                        return error.InvalidEvidenceCoordinate;
                } else if (!backing.read_only_projection and std.mem.indexOfScalar(graph.GlobalBindingId, self.exact_referents, backing.binding) == null)
                    return error.InvalidEvidenceCoordinate;
            }
            if (backing.stored_reference and backing.field == null) return error.InvalidEvidenceCoordinate;
            for (self.observed_backings[0..index]) |previous| {
                if ((previous.binding == backing.binding and previous.field == backing.field and
                    previous.stored_reference == backing.stored_reference) or previous.live == backing.live or
                    previous.initialized == backing.live or (backing.initialized != null and
                    (backing.initialized == previous.initialized or backing.initialized == previous.live)))
                    return error.InvalidEvidenceCoordinate;
            }
        }
        for (self.custody_observations, 0..) |observation, index| {
            try self.validateEvidenceSlot(observation.live);
            const binding = self.semantic.binding(observation.binding);
            const ty = self.semantic.semanticType(binding.ty);
            const receiver = if (ty == .virtual) blk: {
                const value = localVirtualReceiver(self.semantic, binding.initialization orelse return error.InvalidEvidenceCoordinate, binding.ty) orelse
                    return error.InvalidEvidenceCoordinate;
                break :blk self.semantic.semanticType(self.semantic.node(value).ty orelse return error.InvalidEvidenceCoordinate);
            } else ty;
            if (receiver != .pointer or
                std.mem.indexOfScalar(graph.GlobalBindingId, self.custody, observation.target) == null or
                !types.equal(self.semantic, receiver.pointer.child, self.semantic.binding(observation.target).ty))
                return error.InvalidEvidenceCoordinate;
            for (self.custody_observations[0..index]) |previous| {
                if (previous.binding == observation.binding or previous.live == observation.live)
                    return error.InvalidEvidenceCoordinate;
            }
            for (self.authority) |permission| {
                if (permission.read == observation.live or permission.write == observation.live)
                    return error.InvalidEvidenceCoordinate;
            }
            for (self.references) |reference| {
                if (reference.binding == observation.binding or reference.live == observation.live)
                    return error.InvalidEvidenceCoordinate;
            }
            for (self.virtual_handles) |handle| {
                if (handle.live == observation.live) return error.InvalidEvidenceCoordinate;
            }
        }
        for (self.custody, 0..) |binding, index| {
            _ = try self.coordinate(binding);
            const ty = self.semantic.semanticType(self.semantic.binding(binding).ty);
            if (ty == .pointer or (ty == .builtin and ty.builtin == .Bool) or
                types.variants(self.semantic, self.semantic.binding(binding).ty) != null)
                return error.InvalidEvidenceCoordinate;
            if (std.mem.indexOfScalar(graph.GlobalBindingId, self.custody[0..index], binding) != null)
                return error.InvalidEvidenceCoordinate;
        }
        for (self.exact_referents, 0..) |binding, index| {
            _ = try self.coordinate(binding);
            const ty = self.semantic.semanticType(self.semantic.binding(binding).ty);
            if (ty != .pointer) return error.InvalidEvidenceCoordinate;
            const has_unsigned_fields = for (self.unsigned_cells) |cell| {
                if (cell.binding == binding and cell.field != null) break true;
            } else false;
            const has_backing_fields = for (self.observed_backings) |backing| {
                if (backing.binding == binding and backing.field != null) break true;
            } else false;
            if (!has_unsigned_fields and !has_backing_fields and !isSingleBit(self.semantic, ty.pointer.child))
                return error.InvalidEvidenceCoordinate;
            if (std.mem.indexOfScalar(graph.GlobalBindingId, self.exact_referents[0..index], binding) != null)
                return error.InvalidEvidenceCoordinate;
            for (self.references) |reference| {
                if (reference.binding == binding) return error.InvalidEvidenceCoordinate;
            }
        }
        for (self.references, 0..) |reference, index| {
            for (self.references[0..index]) |previous| {
                if (reference.binding == previous.binding) return error.InvalidEvidenceCoordinate;
                if (reference.live != null and reference.live == previous.live) return error.InvalidEvidenceCoordinate;
            }
            if (reference.live) |live| {
                try self.validateEvidenceSlot(live);
                for (self.authority) |permission| {
                    if (permission.read == live or permission.write == live) return error.InvalidEvidenceCoordinate;
                }
                for (self.virtual_handles) |handle| {
                    if (handle.live == live) return error.InvalidEvidenceCoordinate;
                }
            }
        }
        for (self.authority, 0..) |permission, index| {
            _ = try self.coordinate(permission.binding);
            for (self.authority[0..index]) |previous| {
                if (previous.binding == permission.binding) return error.InvalidEvidenceCoordinate;
            }
            if (permission.read) |slot| try self.validateEvidenceSlot(slot);
            if (permission.write) |slot| try self.validateEvidenceSlot(slot);
        }
    }

    fn validateEvidenceSlot(self: Domain, slot: Slot) !void {
        const index = @intFromEnum(slot);
        if (index >= self.unsigned_start and index < self.local_start) return error.InvalidEvidenceCoordinate;
        if (self.bindingAt(index) != null or index >= self.runtime_proof_start) return error.InvalidEvidenceCoordinate;
    }

    fn findObservedBacking(self: Domain, binding: graph.GlobalBindingId, field: ?u32) !Evidence.ObservedBacking {
        return self.findObservation(binding, field, false);
    }

    fn findObservation(self: Domain, binding: graph.GlobalBindingId, field: ?u32, stored_reference: bool) !Evidence.ObservedBacking {
        for (self.observed_backings) |backing| {
            if (backing.binding == binding and backing.field == field and backing.stored_reference == stored_reference)
                return backing;
        }
        return error.UnrepresentedObservation;
    }

    fn evidenceBit(self: Domain, slot: ?Slot) !decision.Formula {
        const id = slot orelse return .yes;
        try self.validateEvidenceSlot(id);
        return self.context.variable(id);
    }

    fn access(self: Domain, slot: Slot, write: bool) !decision.Formula {
        const binding = self.bindingAt(@intFromEnum(slot)) orelse return .yes;
        for (self.authority) |permission| {
            if (permission.binding == binding)
                return self.evidenceBit(if (write) permission.write else permission.read);
        }
        return .yes;
    }

    fn authorized(self: Domain, target: Target, write: bool) !decision.Formula {
        const selected = try self.context.select(target.selector, try self.access(target.when_true, write), try self.access(target.when_false, write));
        return self.context.select(target.ready, try self.context.select(target.live, selected, .no), .no);
    }

    fn bindingSlot(self: Domain, binding: graph.GlobalBindingId) !Slot {
        const ty = self.semantic.semanticType(self.semantic.binding(binding).ty);
        if (ty != .builtin or ty.builtin != .Bool) return error.UnsupportedTransformerNode;
        return self.coordinate(binding);
    }

    fn bindingAt(self: Domain, index: usize) ?graph.GlobalBindingId {
        if (index >= self.bindings.len + self.result_prefix_slots) return null;
        if (self.result_prefix_slots == 0 or index < self.bindings.len - 1) return self.bindings[index];
        return if (index == self.bindings.len + self.result_prefix_slots - 1) self.bindings[self.bindings.len - 1] else null;
    }

    fn coordinate(self: Domain, binding: graph.GlobalBindingId) !Slot {
        if (std.mem.indexOfScalar(graph.GlobalBindingId, self.bindings, binding)) |index| {
            const gap = if (index + 1 == self.bindings.len) self.result_prefix_slots else 0;
            return self.footprint[index + gap];
        }
        if (std.mem.indexOfScalar(graph.GlobalBindingId, self.local_owners, binding)) |index|
            return self.footprint[self.local_start + index];
        if (std.mem.indexOfScalar(graph.GlobalBindingId, self.scalar_locals, binding)) |index|
            return self.footprint[self.scalar_start + index];
        return error.MissingCoordinate;
    }

    const Target = struct { when_false: Slot, when_true: Slot, selector: decision.Formula = .no, live: decision.Formula = .yes, ready: decision.Formula = .yes };

    fn pointerTarget(self: Domain, id: graph.GlobalNodeId, write: bool) !Target {
        const node = self.semantic.node(id);
        const ty = self.semantic.semanticType(node.ty orelse return error.UnsupportedTransformerNode);
        if (ty != .pointer or (write and ty.pointer.mutability != .read_write))
            return error.UnsupportedTransformerNode;
        if (!isSingleBit(self.semantic, ty.pointer.child)) return error.UnsupportedTransformerNode;
        if (node.content == .address_of) {
            const child = self.semantic.node(node.content.address_of).content;
            if (child != .binding_use) return error.UnsupportedTransformerNode;
            if (write and self.semantic.binding(child.binding_use).mutability == .constant)
                return error.UnsupportedTransformerNode;
            if (!types.equal(self.semantic, self.semantic.binding(child.binding_use).ty, ty.pointer.child))
                return error.UnsupportedTransformerNode;
            const slot = try self.coordinate(child.binding_use);
            return .{ .when_false = slot, .when_true = slot };
        }
        if (node.content != .binding_use) return error.UnsupportedTransformerNode;
        if (std.mem.indexOfScalar(graph.GlobalBindingId, self.exact_referents, node.content.binding_use) != null) {
            const slot = try self.coordinate(node.content.binding_use);
            return .{ .when_false = slot, .when_true = slot };
        }
        for (self.references) |reference| {
            if (reference.binding != node.content.binding_use) continue;
            for (reference.targets) |binding| {
                const decl = self.semantic.binding(binding);
                if (!types.equal(self.semantic, decl.ty, ty.pointer.child) or (write and decl.mutability == .constant))
                    return error.UnsupportedTransformerNode;
            }
            return .{
                .when_false = try self.coordinate(reference.targets[0]),
                .when_true = try self.coordinate(reference.targets[1]),
                .selector = try self.context.variable(try self.coordinate(reference.binding)),
                .live = try self.evidenceBit(reference.live),
                .ready = try self.access(try self.coordinate(reference.binding), false),
            };
        }
        return error.UnresolvedReferenceTarget;
    }

    const CustodyTarget = struct {
        binding: graph.GlobalBindingId,
        ready: decision.Formula = .yes,
        observation: ?Slot = null,
    };

    fn indirectCustodyTarget(self: Domain, pointer: graph.GlobalNodeId, required: @import("../primitives/schema.zig").PointerMutability) !?CustodyTarget {
        const ty = self.semantic.semanticType(self.semantic.node(pointer).ty orelse return null);
        if (ty != .pointer or !required.accepts(ty.pointer.mutability)) return null;
        if (freshCustodyTarget(self.semantic, self.custody, pointer)) |binding| return .{ .binding = binding };
        const node = self.semantic.node(forwardedReferenceOperand(self.semantic, pointer)).content;
        if (node != .binding_use) return null;
        for (self.custody_observations) |observation| {
            if (observation.binding != node.binding_use) continue;
            const handle_access = if (self.coordinate(observation.binding) catch null) |handle|
                try self.access(handle, false)
            else
                decision.Formula.yes;
            return .{
                .binding = observation.target,
                .observation = observation.live,
                .ready = try self.context.select(
                    handle_access,
                    try self.evidenceBit(observation.live),
                    .no,
                ),
            };
        }
        return null;
    }

    fn originClasses(self: Domain, binding: graph.GlobalBindingId) []const Slot {
        for (self.custody_origins) |origin| {
            if (origin.binding == binding) return origin.classes;
        }
        return &.{};
    }

    fn fieldOrigin(self: Domain, binding: graph.GlobalBindingId, field_index: u32) ?Slot {
        if (!self.track_owner_fields) return null;
        const fields = ownerOriginFields(self.semantic, self.semantic.binding(binding).ty) orelse return null;
        if (field_index >= fields.len) return null;
        const origins = self.originClasses(binding);
        var index: usize = 1;
        for (self.semantic.fields.items[fields.start..][0..fields.len], 0..) |field, ordinal| {
            if (!carriesAddressAuthorization(self.semantic, field.ty)) continue;
            if (ordinal == field_index) return if (index < origins.len) origins[index] else null;
            index += 1;
        }
        return null;
    }

    fn custodyTransfer(self: Domain, from: graph.GlobalBindingId, source: Slot, to: graph.GlobalBindingId, destination: Slot, authority: decision.Formula) !Product {
        const origins = self.originClasses(from);
        const received = self.originClasses(to);
        if (origins.len != received.len) return error.UnrepresentedObservation;
        const mappings = try self.context.allocator.alloc(Product.ProvenanceMove, origins.len);
        defer self.context.allocator.free(mappings);
        for (origins, received, mappings) |before, after, *mapping| {
            mapping.* = .{ .source = before, .destination = after };
        }
        return Product.moveCustody(source, destination, authority, mappings, self.context, self.arena);
    }

    fn custodyMove(self: Domain, state: State, target: CustodyTarget, rhs: graph.GlobalNodeId) !State {
        if (resultCall(self.semantic, rhs)) |call| {
            if (target.observation != null) return error.UnresolvedReferenceTarget;
            const ty = self.semantic.binding(target.binding).ty;
            if (!types.equal(self.semantic, ty, self.semantic.node(rhs).ty orelse return error.UnsupportedTransformerNode))
                return error.UnsupportedTransformerNode;
            const slot = try self.coordinate(target.binding);
            const permission = try self.context.select(target.ready, try self.access(slot, true), .no);
            return self.directCall(state, call, .{ .slot = slot, .ty = ty, .permission = permission, .owner = target.binding }, false);
        }
        const move = self.semantic.node(rhs).content;
        if (move != .move_value) return error.UnsupportedTransformerNode;
        const source_target: CustodyTarget = switch (self.semantic.node(move.move_value).content) {
            .binding_use => |source| .{ .binding = source },
            .dereference => |read| try self.indirectCustodyTarget(read.pointer, .read_write) orelse return error.UnsupportedTransformerNode,
            else => return error.UnsupportedTransformerNode,
        };
        if (std.mem.indexOfScalar(graph.GlobalBindingId, self.custody, source_target.binding) == null or
            !types.equal(self.semantic, self.semantic.binding(source_target.binding).ty, self.semantic.binding(target.binding).ty))
            return error.UnsupportedTransformerNode;
        const source = try self.coordinate(source_target.binding);
        const destination = try self.coordinate(target.binding);
        var authority = try self.context.select(source_target.ready, target.ready, .no);
        authority = try self.context.select(authority, try self.access(source, false), .no);
        authority = try self.context.select(authority, try self.access(source, true), .no);
        authority = try self.context.select(authority, try self.access(destination, true), .no);
        const effect = try self.custodyTransfer(source_target.binding, source, target.binding, destination, authority);
        const moved = try state.then(effect, self.context, self.arena);
        return self.retireCustodyObservations(moved, source_target.binding, target.binding, .yes);
    }

    fn retireCustodyObservations(self: Domain, state: State, source: graph.GlobalBindingId, destination: graph.GlobalBindingId, when: decision.Formula) !State {
        return self.retireMovedStorage(state, .{ try self.coordinate(source), try self.coordinate(destination) }, when);
    }

    fn retireMovedStorage(self: Domain, state: State, storage: [2]Slot, when: decision.Formula) !State {
        var retired: std.ArrayList(decision.Write) = .empty;
        defer retired.deinit(self.context.allocator);
        try self.collectMovedStorageRetirements(&retired, storage, when);
        return self.applyRetirements(state, retired.items);
    }

    fn collectMovedStorageRetirements(self: Domain, retired: *std.ArrayList(decision.Write), storage: [2]Slot, when: decision.Formula) !void {
        try self.collectRetiredValueObservations(retired, storage, when);
        try self.collectRetiredReservations(retired, .{ .move = storage }, when);
    }

    fn collectRetiredValueObservations(self: Domain, retired: *std.ArrayList(decision.Write), storage: [2]Slot, when: decision.Formula) !void {
        for (self.value_observations) |observation| {
            if (observation.storage == storage[0] or observation.storage == storage[1])
                try self.retireValueObservation(retired, observation.live, when);
        }
        if (self.custody_observations.len == 0) return;
        const bindings = [2]?graph.GlobalBindingId{
            self.storageBinding(storage[0]),
            self.storageBinding(storage[1]),
        };
        for (self.custody_observations) |observation| {
            if (observation.target == bindings[0] or observation.target == bindings[1])
                try self.retireValueObservation(retired, observation.live, when);
        }
    }

    fn storageBinding(self: Domain, slot: Slot) ?graph.GlobalBindingId {
        const index = @intFromEnum(slot);
        if (index >= self.local_start and index < self.scalar_start)
            return self.local_owners[index - self.local_start];
        return self.bindingAt(index);
    }

    fn retireValueObservation(self: Domain, retired: *std.ArrayList(decision.Write), live: Slot, when: decision.Formula) !void {
        const value = if (when == .yes) .no else try self.context.select(when, .no, try self.context.variable(live));
        try retired.append(self.context.allocator, .{ .slot = live, .value = value });
    }

    fn applyRetirements(self: Domain, state: State, retired: []decision.Write) !State {
        if (retired.len == 0) return state;
        std.mem.sortUnstable(decision.Write, retired, {}, struct {
            fn lessThan(_: void, left: decision.Write, right: decision.Write) bool {
                return @intFromEnum(left.slot) < @intFromEnum(right.slot);
            }
        }.lessThan);
        return self.apply(state, .yes, retired);
    }

    fn bindCustodyObservation(
        self: Domain,
        state: State,
        observation: CustodyObservation,
        rhs: graph.GlobalNodeId,
        permission: decision.Formula,
    ) !State {
        const binding = self.semantic.binding(observation.binding);
        const receiver = if (self.semantic.semanticType(binding.ty) == .virtual)
            localVirtualReceiver(self.semantic, rhs, binding.ty) orelse return error.MissingVirtualReceiver
        else
            rhs;
        const ty = self.semantic.semanticType(if (receiver == rhs) binding.ty else self.semantic.node(receiver).ty orelse return error.UnsupportedTransformerNode);
        if (ty != .pointer) return error.UnsupportedTransformerNode;
        const target = try self.indirectCustodyTarget(receiver, ty.pointer.mutability) orelse return error.UnsupportedTransformerNode;
        if (target.binding != observation.target) return error.UnsupportedTransformerNode;
        const owner = try self.coordinate(target.binding);
        const occupied = try self.context.variable(owner);
        const accessible = try self.context.select(try self.access(owner, false), occupied, .no);
        const ready = try self.context.select(target.ready, accessible, .no);
        const safe = try self.context.select(permission, ready, .no);
        return self.apply(state, safe, &.{.{ .slot = observation.live, .value = .yes }});
    }

    fn assignment(self: Domain, state: State, binding: graph.GlobalBindingId, rhs: graph.GlobalNodeId) !State {
        const target = self.semantic.binding(binding);
        if (target.mutability == .constant) return error.UnsupportedTransformerNode;
        const destination = try self.coordinate(binding);
        const permission = try self.access(destination, true);
        const ty = self.semantic.semanticType(target.ty);
        const scalar: Evidence.UnsignedCell = .{ .binding = binding };
        if (unsignedCellIndex(self.unsigned_cells, scalar) != null)
            return self.storeUnsigned(state, scalar, rhs, permission);
        if (self.isOpaqueUnsignedRecordLocal(binding) or self.isOpaqueUnsignedLocal(binding))
            return self.storeOpaqueValue(state, binding, rhs, permission);
        if (std.mem.indexOfScalar(graph.GlobalBindingId, self.custody, binding) != null)
            return self.custodyMove(state, .{ .binding = binding }, rhs);
        for (self.choice_payloads) |payload| {
            if (payload.binding == binding) return self.packChoice(state, payload, rhs, permission);
        }
        if (types.variants(self.semantic, target.ty) != null)
            return self.storeChoice(state, destination, target.ty, rhs, permission);
        if (ty != .pointer) {
            _ = try self.bindingSlot(binding);
            const value = try self.expression(rhs);
            const safe = try self.context.select(value.safe, permission, .no);
            return self.apply(state, safe, &.{.{ .slot = destination, .value = value.value }});
        }

        const source = try self.pointerTarget(rhs, ty.pointer.mutability == .read_write);
        const safe_copy = try self.context.select(source.ready, permission, .no);
        for (self.references) |reference| {
            if (reference.binding != binding) continue;
            const first = try self.bindingSlot(reference.targets[0]);
            const second = try self.bindingSlot(reference.targets[1]);
            const no = try encodeTarget(first, second, source.when_false);
            const yes = try encodeTarget(first, second, source.when_true);
            var writes: [2]decision.Write = undefined;
            writes[0] = .{ .slot = destination, .value = try self.context.select(source.selector, yes, no) };
            if (reference.live) |live| {
                _ = try self.evidenceBit(live);
                writes[1] = .{ .slot = live, .value = source.live };
                return self.apply(state, safe_copy, &writes);
            }
            if (source.live != .yes) return error.UnrepresentedObservation;
            return self.apply(state, safe_copy, writes[0..1]);
        }
        return error.UnresolvedReferenceTarget;
    }

    fn apply(self: Domain, state: State, safety: decision.Formula, writes: []const decision.Write) !State {
        return self.applyEffect(state, .{
            .returns = safety,
            .violates = try self.context.select(safety, .no, .yes),
            .writes = writes,
        });
    }

    fn applyEffect(self: Domain, state: State, effect: decision.Transformer) !State {
        const next = try Product.fromTransformer(effect, self.context, self.arena);
        return state.then(next, self.context, self.arena);
    }

    fn encodeTarget(first: Slot, second: Slot, selected: Slot) !decision.Formula {
        if (selected == first) return .no;
        if (selected == second) return .yes;
        return error.UnresolvedReferenceTarget;
    }

    const Expression = struct { value: decision.Formula, safe: decision.Formula = .yes };

    fn binaryChoice(self: Domain, ty: graph.GlobalTypeId) !graph.VariantRange {
        return value_shape.plainBinaryChoice(self.semantic, ty) orelse error.UnsupportedTransformerNode;
    }

    fn storeChoice(self: Domain, state: State, destination: Slot, ty: graph.GlobalTypeId, rhs: graph.GlobalNodeId, permission: decision.Formula) !State {
        if (resultCall(self.semantic, rhs)) |call| {
            const rhs_ty = self.semantic.node(rhs).ty orelse return error.UnsupportedTransformerNode;
            if (!types.equal(self.semantic, ty, rhs_ty)) return error.UnsupportedTransformerNode;
            _ = try self.binaryChoice(ty);
            return self.directCall(state, call, .{ .slot = destination, .ty = ty, .permission = permission }, false);
        }
        const node = self.semantic.node(rhs).content;
        if (node == .choice_literal) {
            const literal = node.choice_literal;
            if (!types.equal(self.semantic, ty, literal.choice_type)) return error.UnsupportedTransformerNode;
            const variants = try self.binaryChoice(ty);
            const tag = try variantBit(variants, literal.variant);
            const evaluated = if (literal.payload) |payload| try self.evaluatePlainPayload(state, payload) else state;
            return self.apply(evaluated, permission, &.{.{ .slot = destination, .value = tag }});
        }
        const value = try self.choiceValue(rhs, ty);
        const safe = try self.context.select(value.safe, permission, .no);
        return self.apply(state, safe, &.{.{ .slot = destination, .value = value.value }});
    }

    fn variantBit(variants: graph.VariantRange, variant: graph.GlobalVariantId) !decision.Formula {
        const index = @intFromEnum(variant);
        if (index == variants.start) return .no;
        if (index == variants.start + 1) return .yes;
        return error.UnsupportedTransformerNode;
    }

    fn choiceValue(self: Domain, id: graph.GlobalNodeId, ty: graph.GlobalTypeId) !Expression {
        const variants = try self.binaryChoice(ty);
        switch (self.semantic.node(id).content) {
            .choice_literal => |literal| {
                if (literal.payload != null or !types.equal(self.semantic, ty, literal.choice_type))
                    return error.UnsupportedTransformerNode;
                return .{ .value = try variantBit(variants, literal.variant) };
            },
            .binding_use => |binding| {
                if (!types.equal(self.semantic, ty, self.semantic.binding(binding).ty))
                    return error.UnsupportedTransformerNode;
                const slot = try self.coordinate(binding);
                return .{ .value = try self.context.variable(slot), .safe = try self.access(slot, false) };
            },
            .dereference => |read| return self.readSingleBit(read.pointer),
            else => return error.UnsupportedTransformerNode,
        }
    }

    const MatchChoice = struct {
        tag: Expression,
        variants: graph.VariantRange,
        owner: ?Evidence.ChoicePayload = null,
    };

    fn matchChoice(self: Domain, expression_id: graph.GlobalNodeId) !MatchChoice {
        const node = self.semantic.node(expression_id);
        const ty = node.ty orelse return error.UnsupportedTransformerNode;
        if (node.content == .binding_use) {
            const binding = node.content.binding_use;
            for (self.choice_payloads) |payload| {
                if (payload.binding != binding) continue;
                if (!types.equal(self.semantic, ty, self.semantic.binding(binding).ty))
                    return error.UnsupportedTransformerNode;
                const slot = try self.coordinate(binding);
                return .{
                    .tag = .{
                        .value = try self.context.variable(slot),
                        .safe = try self.context.select(try self.access(slot, false), try self.context.variable(payload.initialized), .no),
                    },
                    .variants = types.variants(self.semantic, ty).?,
                    .owner = payload,
                };
            }
        }
        return .{ .tag = try self.choiceValue(expression_id, ty), .variants = try self.binaryChoice(ty) };
    }

    /// These expressions can be forgotten as data only after evaluating
    /// their initialization obligations. Any effectful expression still
    /// needs ordinary graph lowering.
    fn evaluatePlainPayload(self: Domain, state: State, id: graph.GlobalNodeId) anyerror!State {
        const node = self.semantic.node(id);
        const ty = node.ty orelse return error.UnsupportedTransformerNode;
        if (!value_shape.isPlainValue(self.semantic, ty)) return error.UnsupportedTransformerNode;
        if (node.content == .binding_use and value_shape.plainBinaryChoice(self.semantic, ty) != null and
            std.mem.indexOfScalar(graph.GlobalBindingId, self.scalar_locals, node.content.binding_use) != null)
        {
            const choice = try self.choiceValue(id, ty);
            return self.apply(state, choice.safe, &.{});
        }
        if (untrackedUnsigned(self.semantic, ty)) {
            if (self.storageAuthorization(id) != null) return error.UnrepresentedStorageCapability;
            if (try self.opaqueUnsignedAccess(id)) |ready| return self.apply(state, ready, &.{});
        }
        if (value_shape.isUnsignedRecord(self.semantic, ty)) {
            switch (node.content) {
                .binding_use => |binding| if (try self.opaqueRecordBindingAccess(binding)) |ready|
                    return self.apply(state, ready, &.{}),
                .struct_field_access => return self.evaluateOpaqueRecord(state, id),
                else => {},
            }
        }
        switch (node.content) {
            .int_literal, .float_literal, .bool_literal, .char_literal => return state,
            .choice_literal => |choice| return if (choice.payload) |payload| self.evaluatePlainPayload(state, payload) else state,
            .struct_value_literal => |record| {
                // Only resolved fields are evaluated by record construction.
                return self.evaluateRecordFields(state, record.fields, .payload);
            },
            .binding_use, .move_value => {
                const moved = node.content == .move_value;
                const value = if (moved) self.semantic.node(node.content.move_value).content else node.content;
                if (value != .binding_use or std.mem.indexOfScalar(graph.GlobalBindingId, self.plain_payloads, value.binding_use) == null)
                    return error.UnsupportedTransformerNode;
                const slot = try self.coordinate(value.binding_use);
                const live = try self.context.variable(slot);
                var safe = try self.context.select(live, try self.access(slot, false), .no);
                if (moved) safe = try self.context.select(safe, try self.access(slot, true), .no);
                return self.apply(state, safe, if (moved) &.{.{ .slot = slot, .value = .no }} else &.{});
            },
            else => return error.UnsupportedTransformerNode,
        }
    }

    fn packAcquiredRecord(self: Domain, state: State, payload: Evidence.ChoicePayload, value: graph.GlobalNodeId, permission: decision.Formula) !State {
        const node = self.semantic.node(value);
        const ty = node.ty orelse return error.UnsupportedTransformerNode;
        if (node.content != .struct_value_literal or types.isCUnion(self.semantic, ty))
            return error.UnsupportedTransformerNode;
        const record = node.content.struct_value_literal;
        const fields = types.fields(self.semantic, ty) orelse return error.UnsupportedTransformerNode;
        if (record.fields.len != fields.len) return error.UnsupportedTransformerNode;
        const origins = self.originClasses(payload.binding);
        if (origins.len == 0) return error.UnrepresentedStorageCapability;

        var readable = permission;
        var available: ?Slot = null;
        var field_origin: ?Slot = null;
        for (self.semantic.value_fields.items[record.fields.start..][0..record.fields.len], 0..) |field, index| {
            const safe = (try self.opaqueUnsignedAccess(field.value)) orelse return error.UnsupportedTransformerNode;
            readable = try self.context.select(readable, safe, .no);
            if (self.storageAuthorization(field.value)) |authorization| {
                if (available != null) return error.UnrepresentedStorageCapability;
                available = authorization.available;
                field_origin = self.fieldOrigin(payload.binding, @intCast(index)) orelse
                    return error.UnrepresentedStorageCapability;
            }
        }
        // A receipt owns the available authorization. Publishing it
        // does not establish a generation or access to the bytes.
        const authorization = available orelse return error.UnrepresentedStorageCapability;
        const ready = try self.context.select(try self.choiceVacant(payload), readable, .no);
        const prepared = try self.apply(state, ready, &.{});
        const transfer_effect = try Product.moveCustody(authorization, field_origin.?, .yes, &.{}, self.context, self.arena);
        const issued = try prepared.then(transfer_effect, self.context, self.arena);
        return self.apply(issued, .yes, &.{
            .{ .slot = payload.occupied, .value = .yes },
            .{ .slot = origins[0], .value = .yes },
        });
    }

    fn packChoice(self: Domain, state: State, payload: Evidence.ChoicePayload, rhs: graph.GlobalNodeId, permission: decision.Formula) !State {
        const ty = self.semantic.binding(payload.binding).ty;
        const destination = try self.coordinate(payload.binding);
        if (resultCall(self.semantic, rhs)) |call| {
            const rhs_ty = self.semantic.node(rhs).ty orelse return error.UnsupportedTransformerNode;
            if (!types.equal(self.semantic, ty, rhs_ty)) return error.UnsupportedTransformerNode;
            return self.directCall(state, call, .{ .slot = destination, .ty = ty, .permission = permission, .payload = payload }, false);
        }
        const literal = self.semantic.node(rhs).content;
        if (literal == .move_value) {
            const selected = self.semantic.node(literal.move_value).content;
            if (selected != .binding_use) return error.UnsupportedTransformerNode;
            for (self.choice_payloads) |source| {
                if (source.binding != selected.binding_use) continue;
                return self.moveChoice(state, source, payload, permission);
            }
            return error.UnsupportedTransformerNode;
        }
        if (literal != .choice_literal or !types.equal(self.semantic, ty, literal.choice_literal.choice_type))
            return error.UnsupportedTransformerNode;
        const choice = literal.choice_literal;
        const variant = try variantBit(types.variants(self.semantic, ty).?, choice.variant);
        const variant_type = self.semantic.variants.items[@intFromEnum(choice.variant)].payload_type;
        if (choice.payload) |value| {
            const actual = self.semantic.node(value).ty orelse return error.UnsupportedTransformerNode;
            if (variant_type == null or !types.equal(self.semantic, variant_type.?, actual))
                return error.UnsupportedTransformerNode;
        } else if (variant_type != null) return error.UnsupportedTransformerNode;
        const installed = if (choice.variant == payload.variant) blk: {
            const value = choice.payload orelse return error.UnsupportedTransformerNode;
            const move = self.semantic.node(value).content;
            if (move == .struct_value_literal)
                break :blk try self.packAcquiredRecord(state, payload, value, permission);
            if (move != .move_value) return error.UnsupportedTransformerNode;
            const selected = self.semantic.node(move.move_value).content;
            if (selected != .binding_use) return error.UnsupportedTransformerNode;
            const source_binding = selected.binding_use;
            const payload_ty = self.semantic.variants.items[@intFromEnum(payload.variant)].payload_type.?;
            if (std.mem.indexOfScalar(graph.GlobalBindingId, self.custody, source_binding) == null or
                !types.equal(self.semantic, payload_ty, self.semantic.binding(source_binding).ty))
                return error.UnsupportedTransformerNode;
            const source = try self.coordinate(source_binding);
            var authority = try self.context.select(permission, try self.access(source, false), .no);
            authority = try self.context.select(authority, try self.access(source, true), .no);
            const effect = try self.custodyTransfer(source_binding, source, payload.binding, payload.occupied, authority);
            const moved = try state.then(effect, self.context, self.arena);
            break :blk try self.retireCustodyObservations(moved, source_binding, payload.binding, .yes);
        } else blk: {
            const evaluated = if (choice.payload) |value| try self.evaluatePlainPayload(state, value) else state;
            break :blk try self.apply(evaluated, try self.context.select(try self.choiceVacant(payload), permission, .no), &.{});
        };
        // Publish the tag only after transferring the payload. The moved
        // owner has no returning path when the destination was occupied.
        const tag = decision.Write{ .slot = destination, .value = variant };
        const initialized = decision.Write{ .slot = payload.initialized, .value = .yes };
        return self.apply(installed, .yes, &.{ tag, initialized });
    }

    fn choiceVacant(self: Domain, choice: Evidence.ChoicePayload) !decision.Formula {
        const occupied = try self.context.variable(choice.occupied);
        return self.custodyVacant(choice.binding, occupied);
    }

    fn custodyVacant(self: Domain, binding: graph.GlobalBindingId, occupied: decision.Formula) !decision.Formula {
        var vacant = try self.context.select(occupied, .no, .yes);
        for (self.originClasses(binding)) |origin| {
            vacant = try self.context.select(try self.context.variable(origin), .no, vacant);
        }
        return vacant;
    }

    fn choiceResultReady(self: Domain, choice: Evidence.ChoicePayload) !decision.Formula {
        const ty = self.semantic.binding(choice.binding).ty;
        const owner_tag = try variantBit(types.variants(self.semantic, ty).?, choice.variant);
        const tag = try self.context.variable(try self.coordinate(choice.binding));
        const occupied = try self.context.variable(choice.occupied);
        const initialized = try self.context.variable(choice.initialized);
        const expects_owner = if (owner_tag == .yes) tag else try self.context.select(tag, .no, .yes);
        const vacant = try self.choiceVacant(choice);
        const consistent = try self.context.select(expects_owner, occupied, vacant);
        return self.context.select(initialized, consistent, .no);
    }

    fn moveChoice(self: Domain, state: State, source: Evidence.ChoicePayload, destination: Evidence.ChoicePayload, permission: decision.Formula) !State {
        const ty = self.semantic.binding(source.binding).ty;
        if (!types.equal(self.semantic, ty, self.semantic.binding(destination.binding).ty) or source.variant != destination.variant)
            return error.UnsupportedTransformerNode;
        if (source.binding == destination.binding) return error.UnprovedSeparation;
        const source_tag = try self.coordinate(source.binding);
        const destination_tag = try self.coordinate(destination.binding);
        const tag = try self.context.variable(source_tag);
        const owner_tag = try variantBit(types.variants(self.semantic, ty).?, source.variant);
        var ready = try self.context.select(permission, try self.context.variable(source.initialized), .no);
        ready = try self.context.select(ready, try self.access(source_tag, false), .no);
        ready = try self.context.select(ready, try self.access(source_tag, true), .no);
        const checked = try self.apply(state, ready, &.{});

        const owner_effect = try self.custodyTransfer(source.binding, source.occupied, destination.binding, destination.occupied, .yes);
        const empty = try self.context.select(try self.choiceVacant(source), try self.choiceVacant(destination), .no);
        const non_owner = try Product.fromTransformer(.{
            .returns = empty,
            .violates = try self.context.select(empty, .no, .yes),
        }, self.context, self.arena);
        const tag_entry = try self.context.variable(decision.Relation.coordinate(source_tag, .input));
        const owner_entry = if (owner_tag == .yes) tag_entry else try self.context.select(tag_entry, .no, .yes);
        const effect = try Product.branch(owner_entry, owner_effect, non_owner, self.context, self.arena);
        const moved = try checked.then(effect, self.context, self.arena);
        var updates = [_]decision.Write{
            .{ .slot = destination_tag, .value = tag },
            .{ .slot = source.initialized, .value = .no },
            .{ .slot = destination.initialized, .value = .yes },
        };
        std.mem.sortUnstable(decision.Write, &updates, {}, struct {
            fn lessThan(_: void, left: decision.Write, right: decision.Write) bool {
                return @intFromEnum(left.slot) < @intFromEnum(right.slot);
            }
        }.lessThan);
        const installed = try self.apply(moved, .yes, &updates);
        return self.retireCustodyObservations(installed, source.binding, destination.binding, .yes);
    }

    fn moveChoicePayload(self: Domain, state: State, payload: Evidence.ChoicePayload, target: graph.GlobalBindingId) !State {
        const payload_ty = self.semantic.variants.items[@intFromEnum(payload.variant)].payload_type.?;
        if (std.mem.indexOfScalar(graph.GlobalBindingId, self.custody, target) == null or
            !types.equal(self.semantic, payload_ty, self.semantic.binding(target).ty))
            return error.UnsupportedTransformerNode;
        const source = try self.coordinate(payload.binding);
        const destination = try self.coordinate(target);
        const authority = try self.context.select(try self.access(source, true), try self.access(destination, true), .no);
        const move = try self.custodyTransfer(payload.binding, payload.occupied, target, destination, authority);
        const moved = try state.then(move, self.context, self.arena);
        const consumed = try self.apply(moved, .yes, &.{.{ .slot = payload.initialized, .value = .no }});
        return self.retireCustodyObservations(consumed, payload.binding, target, .yes);
    }

    fn choicePredicate(self: Domain, test_node: @FieldType(flow_mod.Flow.Block.Action, "condition")) !Expression {
        const test_info = test_node.choice_test orelse return self.expression(test_node.expression);
        const actual_type = self.semantic.node(test_info.choice_value).ty orelse return error.UnsupportedTransformerNode;
        if (!types.equal(self.semantic, actual_type, test_info.choice_type)) return error.UnsupportedTransformerNode;
        const choice = try self.matchChoice(test_info.choice_value);
        const value = choice.tag;
        const variant = try variantBit(choice.variants, test_info.variant);
        const predicate = if ((variant == .yes) == test_info.then_has_variant)
            value.value
        else
            try self.context.select(value.value, .no, .yes);
        return .{ .value = predicate, .safe = value.safe };
    }

    const Unsigned = struct {
        bits: [64]decision.Formula = undefined,
        safe: decision.Formula = .yes,
    };

    fn unsignedCells(self: Domain, cell: Evidence.UnsignedCell, width: usize) ![64]Slot {
        const position = unsignedCellIndex(self.unsigned_cells, cell) orelse {
            if (cell.field != null) return error.UnsupportedTransformerNode;
            var start = self.unsigned_local_start;
            for (self.unsigned_locals) |binding| {
                if (binding == cell.binding) {
                    var local: [64]Slot = undefined;
                    @memcpy(local[0..width], self.unsigned_order[start..][0..width]);
                    return local;
                }
                start += try unsignedWidth(self.semantic, self.semantic.binding(binding).ty);
            }
            return error.UnsupportedTransformerNode;
        };
        var cursor = self.unsigned_start;
        var cells: [64]Slot = undefined;
        for (0..width) |index| {
            for (self.unsigned_cells, 0..) |input, ordinal| {
                if (index >= try unsignedWidth(self.semantic, try unsignedCellType(self.semantic, input))) continue;
                if (position == ordinal) cells[index] = self.unsigned_order[cursor];
                cursor += 1;
            }
        }
        return cells;
    }

    fn writeOwnerScalar(self: Domain, state: State, binding: graph.GlobalBindingId, field: u32, rhs: graph.GlobalNodeId) !?State {
        if (!self.track_owner_fields or std.mem.indexOfScalar(graph.GlobalBindingId, self.custody, binding) == null)
            return null;
        const record = self.semantic.binding(binding);
        if (types.isCUnion(self.semantic, record.ty)) return null;
        const fields = types.fields(self.semantic, record.ty) orelse return error.InvalidEvidenceCoordinate;
        if (field >= fields.len) return error.InvalidEvidenceCoordinate;
        const field_ty = self.semantic.fields.items[fields.start + field].ty;
        if (!untrackedUnsigned(self.semantic, field_ty)) return null;
        if (!types.equal(self.semantic, field_ty, self.semantic.node(rhs).ty orelse return error.UnsupportedTransformerNode))
            return error.UnsupportedTransformerNode;
        const readable = (try self.opaqueUnsignedAccess(rhs)) orelse return error.UnsupportedTransformerNode;
        const owner = try self.coordinate(binding);
        const write_ready = try self.context.select(try self.context.variable(owner), try self.access(owner, true), .no);
        const ordinary_value = if (self.storageAuthorization(rhs)) |authorization|
            try self.context.select(try self.context.variable(authorization.live), .no, .yes)
        else
            .yes;
        const safe = try self.context.select(readable, try self.context.select(write_ready, ordinary_value, .no), .no);
        if (self.fieldOrigin(binding, field)) |origin|
            return try self.apply(state, safe, &.{.{ .slot = origin, .value = .no }});
        return try self.apply(state, safe, &.{});
    }

    fn fieldCell(self: Domain, pointer: graph.GlobalNodeId, field: u32, write: bool) !Evidence.UnsignedCell {
        const node = self.semantic.node(pointer);
        if (node.content != .binding_use) return error.UnsupportedTransformerNode;
        const ty = self.semantic.semanticType(node.ty orelse return error.UnsupportedTransformerNode);
        if (ty != .pointer or (write and ty.pointer.mutability != .read_write) or
            !types.equal(self.semantic, node.ty.?, self.semantic.binding(node.content.binding_use).ty))
            return error.UnsupportedTransformerNode;
        const cell: Evidence.UnsignedCell = .{ .binding = node.content.binding_use, .field = field };
        if (unsignedCellIndex(self.unsigned_cells, cell) == null) return error.UnresolvedReferenceTarget;
        return cell;
    }

    fn loadUnsigned(self: Domain, cell: Evidence.UnsignedCell, ty: graph.GlobalTypeId, width: usize) !Unsigned {
        if (!types.equal(self.semantic, ty, try unsignedCellType(self.semantic, cell))) return error.UnsupportedTransformerNode;
        const allowed = if (cell.field == null and std.mem.indexOfScalar(graph.GlobalBindingId, self.unsigned_locals, cell.binding) != null)
            .yes
        else if (cell.field != null and self.semantic.semanticType(self.semantic.binding(cell.binding).ty) == .pointer)
            try self.enclosingAccess(cell.binding, false)
        else
            try self.access(try self.coordinate(cell.binding), false);
        var result: Unsigned = .{ .safe = allowed };
        const cells = try self.unsignedCells(cell, width);
        for (result.bits[0..width], cells[0..width]) |*bit, slot| bit.* = try self.context.variable(slot);
        return result;
    }

    fn storeUnsigned(self: Domain, state: State, cell: Evidence.UnsignedCell, rhs: graph.GlobalNodeId, permission: decision.Formula) !State {
        const ty = try unsignedCellType(self.semantic, cell);
        if (!types.equal(self.semantic, ty, self.semantic.node(rhs).ty orelse return error.UnsupportedTransformerNode))
            return error.UnsupportedTransformerNode;
        const width = try unsignedWidth(self.semantic, ty);
        const value = try self.unsigned(rhs, width);
        const cells = try self.unsignedCells(cell, width);
        var writes: [64]decision.Write = undefined;
        for (writes[0..width], cells[0..width], value.bits[0..width]) |*write, slot, bit|
            write.* = .{ .slot = slot, .value = bit };
        return self.apply(state, try self.context.select(value.safe, permission, .no), writes[0..width]);
    }

    fn unsigned(self: Domain, id: graph.GlobalNodeId, width: usize) anyerror!Unsigned {
        const node = self.semantic.node(id);
        var result: Unsigned = .{};
        switch (node.content) {
            .int_literal => |value| {
                if (value < 0 or value >= @as(i128, 1) << @as(u7, @intCast(width))) return error.UnsupportedTransformerNode;
                const bits: u64 = @intCast(value);
                for (result.bits[0..width], 0..) |*bit, index|
                    bit.* = if ((bits >> @as(u6, @intCast(index))) & 1 != 0) .yes else .no;
            },
            .binding_use => |binding| return self.loadUnsigned(.{ .binding = binding }, node.ty orelse return error.UnsupportedTransformerNode, width),
            .struct_field_access => |field| {
                const base_node = self.semantic.node(field.value);
                const base = base_node.content;
                const cell: Evidence.UnsignedCell = switch (base) {
                    .dereference => |read| try self.fieldCell(read.pointer, field.field_index, false),
                    .binding_use => |binding| blk: {
                        const base_type = base_node.ty orelse return error.UnsupportedTransformerNode;
                        if (self.semantic.semanticType(base_type) == .pointer or
                            !types.equal(self.semantic, base_type, self.semantic.binding(binding).ty))
                            return error.UnsupportedTransformerNode;
                        break :blk .{ .binding = binding, .field = field.field_index };
                    },
                    else => return error.UnsupportedTransformerNode,
                };
                return self.loadUnsigned(cell, node.ty orelse return error.UnsupportedTransformerNode, width);
            },
            .binary_operation => |op| {
                const ty = node.ty orelse return error.UnsupportedTransformerNode;
                if (op.operator != .addition or
                    !types.equal(self.semantic, ty, self.semantic.node(op.left).ty orelse return error.UnsupportedTransformerNode) or
                    !types.equal(self.semantic, ty, self.semantic.node(op.right).ty orelse return error.UnsupportedTransformerNode))
                    return error.UnsupportedTransformerNode;
                const left = try self.unsigned(op.left, width);
                const right = try self.unsigned(op.right, width);
                result.safe = try self.context.select(left.safe, right.safe, .no);
                var carry: decision.Formula = .no;
                for (result.bits[0..width], left.bits[0..width], right.bits[0..width]) |*bit, lhs, rhs| {
                    const different = try self.xorBits(lhs, rhs);
                    bit.* = try self.xorBits(different, carry);
                    carry = try self.context.select(different, carry, lhs);
                }
            },
            else => return error.UnsupportedTransformerNode,
        }
        return result;
    }

    fn isOpaqueUnsignedRecordLocal(self: Domain, binding: graph.GlobalBindingId) bool {
        return (self.fresh_unsigned_result == binding or
            std.mem.indexOfScalar(graph.GlobalBindingId, self.scalar_locals, binding) != null) and
            value_shape.isUnsignedRecord(self.semantic, self.semantic.binding(binding).ty);
    }

    fn opaqueRecordBindingAccess(self: Domain, binding: graph.GlobalBindingId) !?decision.Formula {
        if (!value_shape.isUnsignedRecord(self.semantic, self.semantic.binding(binding).ty)) return null;
        if (self.isOpaqueUnsignedRecordLocal(binding)) {
            const slot = try self.coordinate(binding);
            return try self.context.select(try self.context.variable(slot), try self.access(slot, false), .no);
        }
        if (std.mem.indexOfScalar(graph.GlobalBindingId, self.opaque_unsigned_inputs, binding) == null) return null;
        return try self.access(try self.coordinate(binding), false);
    }

    fn evaluateOpaqueRecord(self: Domain, state: State, id: graph.GlobalNodeId) anyerror!State {
        const node = self.semantic.node(id);
        const ty = node.ty orelse return error.UnsupportedTransformerNode;
        if (!opaqueResultType(self.semantic, ty)) return error.UnsupportedTransformerNode;
        if (projectedCall(self.semantic, id)) |call|
            return self.directCall(state, call, null, true);
        if (untrackedUnsigned(self.semantic, ty)) {
            if (self.storageAuthorization(id) != null) return error.UnrepresentedStorageCapability;
            return self.apply(state, (try self.opaqueUnsignedAccess(id)) orelse return error.UnsupportedTransformerNode, &.{});
        }
        switch (node.content) {
            .struct_value_literal => |record| return self.evaluateRecordFields(state, record.fields, .unsigned),
            .binding_use => |binding| return self.apply(state, (try self.opaqueRecordBindingAccess(binding)) orelse return error.UnsupportedTransformerNode, &.{}),
            .struct_field_access => |field| {
                const parent_type = self.semantic.node(field.value).ty orelse return error.UnsupportedTransformerNode;
                if (!value_shape.isUnsignedRecord(self.semantic, parent_type) or types.isCUnion(self.semantic, parent_type))
                    return error.UnsupportedTransformerNode;
                const field_type = value_shape.projectedType(self.semantic, parent_type, .{ .field = field.field_index }) orelse
                    return error.UnsupportedTransformerNode;
                if (!types.equal(self.semantic, field_type, ty)) return error.UnsupportedTransformerNode;
                return self.evaluateOpaqueRecord(state, field.value);
            },
            else => return error.UnsupportedTransformerNode,
        }
    }

    fn evaluateRecordFields(self: Domain, state: State, fields: @FieldType(@FieldType(graph.Node.Content, "struct_value_literal"), "fields"), comptime mode: enum { payload, unsigned }) anyerror!State {
        var next = state;
        for (self.semantic.value_fields.items[fields.start..][0..fields.len]) |field| {
            next = switch (mode) {
                .payload => try self.evaluatePlainPayload(next, field.value),
                .unsigned => try self.evaluateOpaqueRecord(next, field.value),
            };
        }
        return next;
    }

    fn isOpaqueUnsignedLocal(self: Domain, binding: graph.GlobalBindingId) bool {
        if (self.fresh_unsigned_result == binding or std.mem.indexOfScalar(graph.GlobalBindingId, self.opaque_outputs, binding) != null) return true;
        return self.opaque_unsigned_reads and
            std.mem.indexOfScalar(graph.GlobalBindingId, self.scalar_locals, binding) != null and
            untrackedUnsigned(self.semantic, self.semantic.binding(binding).ty);
    }

    const AuthorizationProjection = struct {
        available: Slot,
        live: Slot,
    };

    fn storageAuthorization(self: Domain, value: graph.GlobalNodeId) ?AuthorizationProjection {
        var current = value;
        for (0..self.scalar_locals.len + 1) |depth| {
            const node = self.semantic.node(current).content;
            if (node == .struct_field_access) {
                // A lexical copy of a field captured its old value. The
                // current field coordinate cannot justify that snapshot.
                if (depth != 0) return null;
                const base = self.semantic.node(node.struct_field_access.value).content;
                if (base != .binding_use) return null;
                if (std.mem.indexOfScalar(graph.GlobalBindingId, self.custody, base.binding_use) == null) return null;
                const cell = self.fieldOrigin(base.binding_use, node.struct_field_access.field_index) orelse return null;
                return .{ .available = cell, .live = cell };
            }
            if (node != .binding_use) return null;
            const binding = node.binding_use;
            for (self.storage_authorizations) |authorization| {
                if (authorization.binding == binding)
                    return .{ .available = authorization.available, .live = authorization.live };
            }
            if (std.mem.indexOfScalar(graph.GlobalBindingId, self.scalar_locals, binding) == null) return null;
            const local = self.semantic.binding(binding);
            if (local.mutability != .constant or !untrackedUnsigned(self.semantic, local.ty)) return null;
            current = local.initialization orelse return null;
        }
        return null;
    }

    fn observeStorageAuthorization(self: Domain, state: State, call: @FieldType(graph.Node.Content, "function_call"), input: u32) !State {
        const arguments = self.semantic.node(call.input).content;
        if (arguments != .struct_value_literal) return error.UnsupportedTransformerNode;
        const fields = arguments.struct_value_literal.fields;
        if (fields.len != 1 or input != 0) return error.InvalidEvidenceCoordinate;
        const value = self.semantic.value_fields.items[fields.start + input].value;
        const readable = (try self.opaqueUnsignedAccess(value)) orelse return error.UnsupportedTransformerNode;
        const read = try self.apply(state, readable, &.{});
        if (self.storageAuthorization(value)) |authorization| {
            const check = try Product.useAuthorization(&.{.{ .selected = .yes, .available = authorization.live }}, .check, self.context, self.arena);
            return read.then(check, self.context, self.arena);
        }
        return error.UnrepresentedStorageCapability;
    }

    fn consumeInheritedStorage(self: Domain, state: State, call: @FieldType(graph.Node.Content, "function_call"), input: u32) !State {
        const arguments = self.semantic.node(call.input).content;
        if (arguments != .struct_value_literal) return error.UnsupportedTransformerNode;
        const fields = arguments.struct_value_literal.fields;
        if (fields.len != 2 or input != 0) return error.InvalidEvidenceCoordinate;
        const address = self.semantic.value_fields.items[fields.start].value;
        const root = self.semantic.value_fields.items[fields.start + 1].value;
        const readable = (try self.opaqueUnsignedAccess(address)) orelse return error.UnsupportedTransformerNode;
        const authorization = self.storageAuthorization(address) orelse return error.UnrepresentedStorageCapability;
        const ready = try self.context.select(readable, try self.liveReceiptAccess(root), .no);
        return self.spendStorageAuthorization(state, authorization, ready);
    }

    fn spendStorageAuthorization(self: Domain, state: State, authorization: AuthorizationProjection, ready: decision.Formula) !State {
        // Retire observations only on the normal edge of the consume.
        // Availability belongs to the receipt. The evaluated address
        // must independently observe a live authorization.
        const live = try self.context.variable(authorization.live);
        const permitted = try self.context.select(ready, live, .no);
        const prepared = try self.apply(state, permitted, &.{});
        const consume = try Product.useAuthorization(&.{.{ .selected = .yes, .available = authorization.available }}, .consume, self.context, self.arena);
        const spent = try prepared.then(consume, self.context, self.arena);
        if (authorization.live == authorization.available) return self.retirePublishedAddressObservers(spent);
        return self.apply(spent, .yes, &.{.{ .slot = authorization.live, .value = .no }});
    }

    fn retirePublishedAddressObservers(self: Domain, state: State) !State {
        if (self.storage_authorizations.len == 0) return state;
        var retirement: Product = .{};
        for (self.storage_authorizations) |authorization| {
            const available = try self.context.variable(authorization.available);
            const live = try self.context.variable(authorization.live);
            const writes = [_]decision.Write{.{
                .slot = authorization.live,
                .value = try self.context.select(available, live, .no),
            }};
            const scope = self.footprint[@intFromEnum(authorization.live)..][0..2];
            std.debug.assert(scope[1] == authorization.available);
            const relation = try decision.Relation.fromTransformer(.{ .writes = &writes }, scope, self.context);
            try retirement.append(.{ .footprint = scope, .relation = relation }, self.context, self.arena);
        }
        // Compose once, keeping the effects for independent acquisitions
        // in separate factors.
        return state.then(retirement, self.context, self.arena);
    }

    fn acquireStorage(self: Domain, state: State, binding: graph.GlobalBindingId, call: @FieldType(graph.Node.Content, "function_call")) !State {
        const registry = @import("../primitives/registry.zig");
        const callee = self.semantic.function(call.callee);
        const footprint = registry.memoryAccesses(callee.safety_primitive) orelse return error.UnsupportedTransformerNode;
        if (footprint.len != 0) return error.UnsupportedTransformerNode;
        const arguments = self.semantic.node(call.input).content;
        if (arguments != .struct_value_literal) return error.UnsupportedTransformerNode;
        const fields = arguments.struct_value_literal.fields;
        if (fields.len != callee.input.len) return error.InvalidEvidenceCoordinate;
        const authorization = for (self.storage_authorizations) |authorization| {
            if (authorization.binding == binding) break authorization;
        } else return error.UnrepresentedStorageCapability;

        var safe: decision.Formula = .yes;
        for (self.semantic.value_fields.items[fields.start..][0..fields.len]) |field| {
            const ty = self.semantic.node(field.value).ty orelse return error.UnsupportedTransformerNode;
            const readable = if (value_shape.describe(self.semantic, ty) == .reference)
                try self.liveReceiptAccess(field.value)
            else
                (try self.opaqueUnsignedAccess(field.value)) orelse return error.UnsupportedTransformerNode;
            safe = try self.context.select(safe, readable, .no);
        }
        const initialized = try self.coordinate(binding);
        // The primitive's authorization is local until a value transport
        // explicitly carries it across the function boundary.
        return self.apply(state, safe, &.{
            .{ .slot = initialized, .value = .yes },
            .{ .slot = authorization.live, .value = .yes },
            .{ .slot = authorization.available, .value = .yes },
        });
    }

    fn storeOpaqueValue(self: Domain, state: State, binding: graph.GlobalBindingId, rhs: graph.GlobalNodeId, permission: decision.Formula) !State {
        for (self.storage_authorizations) |authorization| {
            if (authorization.binding == binding) return error.UnrepresentedStorageCapability;
        }
        const ty = self.semantic.binding(binding).ty;
        const rhs_type = self.semantic.node(rhs).ty orelse return error.UnsupportedTransformerNode;
        if (!types.equal(self.semantic, ty, rhs_type)) return error.UnsupportedTransformerNode;
        const slot = try self.coordinate(binding);
        const scalar = untrackedUnsigned(self.semantic, ty);
        const evaluated = if (callResult(self.semantic, rhs)) |selected| blk: {
            const call = selected.call;
            if ((selected.field orelse 0) == 0 and
                if (@intFromEnum(call.callee) < self.semantic.functions.items.len)
                    self.semantic.function(call.callee).output.len == 1
                else
                    scalar)
                return self.directCall(state, call, .{ .slot = slot, .ty = ty, .permission = permission }, false);
            break :blk try self.directCall(state, call, null, true);
        } else if (scalar) {
            const readable = (try self.opaqueUnsignedAccess(rhs)) orelse return error.UnsupportedTransformerNode;
            if (self.storageAuthorization(rhs) != null and
                (self.fresh_unsigned_result == binding or std.mem.indexOfScalar(graph.GlobalBindingId, self.opaque_outputs, binding) != null or self.semantic.binding(binding).mutability != .constant))
                return error.UnrepresentedStorageCapability;
            const safe = try self.context.select(readable, permission, .no);
            return self.apply(state, safe, &.{.{ .slot = slot, .value = .yes }});
        } else try self.evaluateOpaqueRecord(state, rhs);
        return self.apply(evaluated, permission, &.{.{ .slot = slot, .value = .yes }});
    }

    /// Compute the safety of evaluating an integer without constructing its
    /// value. Only operations with no memory effects are admitted here.
    fn opaqueUnsignedAccess(self: Domain, id: graph.GlobalNodeId) anyerror!?decision.Formula {
        const node = self.semantic.node(id);
        const ty = node.ty orelse return null;
        if (!untrackedUnsigned(self.semantic, ty)) return null;
        return switch (node.content) {
            .int_literal => .yes,
            .binding_use => |binding| blk: {
                if (self.isOpaqueUnsignedLocal(binding)) {
                    const slot = try self.coordinate(binding);
                    break :blk try self.context.select(try self.context.variable(slot), try self.access(slot, false), .no);
                }
                if (std.mem.indexOfScalar(graph.GlobalBindingId, self.opaque_unsigned_inputs, binding) == null)
                    break :blk null;
                const parameter = self.semantic.binding(binding);
                if (parameter.mutability != .constant or parameter.deferred_initialization)
                    return error.InvalidEvidenceCoordinate;
                break :blk try self.access(try self.coordinate(binding), false);
            },
            .struct_field_access => |field| blk: {
                if (!self.opaque_unsigned_reads) break :blk null;
                var root = self.semantic.node(field.value).content;
                var first_field = field.field_index;
                while (root == .struct_field_access) {
                    const projection = root.struct_field_access;
                    const parent_ty = self.semantic.node(projection.value).ty orelse break :blk null;
                    if (types.isCUnion(self.semantic, parent_ty)) break :blk null;
                    const projected_ty = value_shape.projectedType(self.semantic, parent_ty, .{ .field = projection.field_index }) orelse break :blk null;
                    if (!value_shape.isUnsignedRecord(self.semantic, projected_ty)) break :blk null;
                    first_field = projection.field_index;
                    root = self.semantic.node(projection.value).content;
                }
                if (root == .binding_use) {
                    if (try self.opaqueRecordBindingAccess(root.binding_use)) |ready| break :blk ready;
                }
                const base = self.semantic.node(field.value).content;
                if (base == .binding_use) {
                    const binding = base.binding_use;
                    if (std.mem.indexOfScalar(graph.GlobalBindingId, self.custody, binding) == null)
                        break :blk null;
                    const record = self.semantic.binding(binding);
                    if (types.isCUnion(self.semantic, record.ty)) break :blk null;
                    const fields = types.fields(self.semantic, record.ty) orelse break :blk null;
                    if (field.field_index >= fields.len or
                        !types.equal(self.semantic, ty, self.semantic.fields.items[fields.start + field.field_index].ty))
                        return error.InvalidEvidenceCoordinate;
                    const owner = try self.coordinate(binding);
                    // Whole custody witnesses initialized fields. Numeric
                    // evaluation alone does not grant their provenance.
                    break :blk try self.context.select(try self.context.variable(owner), try self.access(owner, false), .no);
                }
                if (root != .dereference) break :blk null;
                const pointer = self.semantic.node(root.dereference.pointer);
                if (pointer.content != .binding_use) break :blk null;
                const binding = pointer.content.binding_use;
                const parameter = self.semantic.binding(binding);
                const reference = self.semantic.semanticType(parameter.ty);
                if (reference != .pointer or parameter.mutability != .constant or
                    parameter.deferred_initialization) break :blk null;
                if (unsignedCellIndex(self.unsigned_cells, .{ .binding = binding, .field = first_field }) != null)
                    break :blk null;
                _ = self.findObservedBacking(binding, null) catch break :blk null;
                break :blk try self.enclosingAccess(binding, false);
            },
            .binary_operation => |op| blk: {
                // Both operands are evaluated before any runtime arithmetic
                // failure. Keeping a possible continuation for a zero divisor
                // overapproximates execution without suppressing their reads.
                const left = (try self.opaqueUnsignedAccess(op.left)) orelse break :blk null;
                const right = (try self.opaqueUnsignedAccess(op.right)) orelse break :blk null;
                break :blk try self.context.select(left, right, .no);
            },
            else => null,
        };
    }

    fn opaqueComparisonAccess(self: Domain, id: graph.GlobalNodeId) !?decision.Formula {
        if (!self.opaque_unsigned_reads and self.opaque_unsigned_inputs.len == 0) return null;
        const node = self.semantic.node(id).content;
        if (node != .comparison) return null;
        const comparison_node = node.comparison;
        if (comparison_node.operator == .equal or comparison_node.operator == .not_equal) {
            if (self.semantic.node(comparison_node.right).content == .bool_literal)
                return self.opaqueComparisonAccess(comparison_node.left);
            if (self.semantic.node(comparison_node.left).content == .bool_literal)
                return self.opaqueComparisonAccess(comparison_node.right);
        }
        const left = (try self.opaqueUnsignedAccess(node.comparison.left)) orelse return null;
        const right = (try self.opaqueUnsignedAccess(node.comparison.right)) orelse return null;
        return try self.context.select(left, right, .no);
    }

    /// Sequence effects for comparisons whose numeric outcomes are opaque.
    /// The caller can send the resulting state down either runtime edge.
    fn opaqueCallComparison(self: Domain, state: State, id: graph.GlobalNodeId) anyerror!?State {
        const node = self.semantic.node(id).content;
        if (node != .comparison) return null;
        const op = node.comparison;
        const calls = comparisonCalls(self.semantic, id);
        if (calls[0] == null and calls[1] == null) return null;
        var next = state;
        for ([_]graph.GlobalNodeId{ op.left, op.right }, calls) |operand, call| {
            const ty = self.semantic.node(operand).ty orelse return error.UnsupportedTransformerNode;
            if (!untrackedUnsigned(self.semantic, ty)) return error.UnsupportedTransformerNode;
            next = if (call) |callee|
                try self.directCall(next, callee, null, true)
            else
                try self.apply(next, (try self.opaqueUnsignedAccess(operand)) orelse return error.UnsupportedTransformerNode, &.{});
            if (next.isBottom()) break;
        }
        return next;
    }

    const ConditionPaths = struct {
        passes: decision.Formula,
        fails: decision.Formula,
        violates: decision.Formula,
    };

    fn exactCondition(self: Domain, value: Expression) !ConditionPaths {
        return .{
            .passes = try self.context.select(value.safe, value.value, .no),
            .fails = try self.context.select(value.safe, try self.context.select(value.value, .no, .yes), .no),
            .violates = try self.context.select(value.safe, .no, .yes),
        };
    }

    fn conditionPaths(self: Domain, id: graph.GlobalNodeId) anyerror!ConditionPaths {
        if (try self.opaqueComparisonAccess(id)) |safe| {
            return .{ .passes = safe, .fails = safe, .violates = try self.context.select(safe, .no, .yes) };
        }
        const node = self.semantic.node(id).content;
        if (node != .logical_operation) return self.exactCondition(try self.expression(id));
        const op = node.logical_operation;
        const left = try self.conditionPaths(op.left);
        const and_op = op.operator == .and_;
        const evaluate_right = if (and_op) left.passes else left.fails;
        if (evaluate_right == .no) return left;
        const right = try self.conditionPaths(op.right);
        const short_circuit = if (and_op) left.fails else left.passes;
        const right_same = if (and_op) right.fails else right.passes;
        const right_opposite = if (and_op) right.passes else right.fails;
        const same = try self.context.select(short_circuit, .yes, try self.context.select(evaluate_right, right_same, .no));
        const opposite = try self.context.select(evaluate_right, right_opposite, .no);
        return .{
            .passes = if (and_op) opposite else same,
            .fails = if (and_op) same else opposite,
            .violates = try self.context.select(left.violates, .yes, try self.context.select(evaluate_right, right.violates, .no)),
        };
    }

    fn xorBits(self: Domain, lhs: decision.Formula, rhs: decision.Formula) !decision.Formula {
        return self.context.select(lhs, try self.context.select(rhs, .no, .yes), rhs);
    }

    fn comparison(self: Domain, op: @FieldType(graph.Node.Content, "comparison")) anyerror!Expression {
        const left_type = self.semantic.node(op.left).ty orelse return error.UnsupportedTransformerNode;
        const right_type = self.semantic.node(op.right).ty orelse return error.UnsupportedTransformerNode;
        if (!types.equal(self.semantic, left_type, right_type)) return error.UnsupportedTransformerNode;
        if (types.isBuiltin(self.semantic, left_type, .Bool)) {
            if (op.operator != .equal and op.operator != .not_equal) return error.UnsupportedTransformerNode;
            const left = try self.expression(op.left);
            const right = try self.expression(op.right);
            const equal = try self.context.select(left.value, right.value, try self.context.select(right.value, .no, .yes));
            return .{
                .safe = try self.context.select(left.safe, right.safe, .no),
                .value = if (op.operator == .equal) equal else try self.context.select(equal, .no, .yes),
            };
        }
        const width = try unsignedWidth(self.semantic, left_type);
        const left = try self.unsigned(op.left, width);
        const right = try self.unsigned(op.right, width);
        const lhs = left.bits[0..width];
        const rhs = right.bits[0..width];
        const value = switch (op.operator) {
            .equal => try self.unsignedEqual(lhs, rhs),
            .not_equal => try self.context.select(try self.unsignedEqual(lhs, rhs), .no, .yes),
            .less_than => try self.unsignedOrdered(lhs, rhs, false),
            .less_than_or_equal => try self.unsignedOrdered(lhs, rhs, true),
            .greater_than => try self.unsignedOrdered(rhs, lhs, false),
            .greater_than_or_equal => try self.unsignedOrdered(rhs, lhs, true),
        };
        return .{ .safe = try self.context.select(left.safe, right.safe, .no), .value = value };
    }

    fn unsignedEqual(self: Domain, lhs: []const decision.Formula, rhs: []const decision.Formula) !decision.Formula {
        var equal: decision.Formula = .yes;
        var bit = lhs.len;
        // Prepend low-order comparisons to the high-order suffix.
        while (bit != 0) {
            bit -= 1;
            const a = lhs[bit];
            const b = rhs[bit];
            equal = try self.context.select(a, try self.context.select(b, equal, .no), try self.context.select(b, .no, equal));
        }
        return equal;
    }

    fn unsignedOrdered(self: Domain, lhs: []const decision.Formula, rhs: []const decision.Formula, inclusive: bool) !decision.Formula {
        var ordered: decision.Formula = if (inclusive) .yes else .no;
        // Each more significant differing bit overrides the lower bits.
        for (lhs, rhs) |a, b|
            ordered = try self.context.select(a, try self.context.select(b, ordered, .no), try self.context.select(b, .yes, ordered));
        return ordered;
    }

    fn readSingleBit(self: Domain, pointer: graph.GlobalNodeId) !Expression {
        const target = try self.pointerTarget(pointer, false);
        return .{
            .value = try self.context.select(target.selector, try self.context.variable(target.when_true), try self.context.variable(target.when_false)),
            .safe = try self.authorized(target, false),
        };
    }

    fn expression(self: Domain, id: graph.GlobalNodeId) anyerror!Expression {
        return switch (self.semantic.node(id).content) {
            .bool_literal => |literal| .{ .value = if (literal) .yes else .no },
            .binding_use => |binding| blk: {
                const slot = try self.bindingSlot(binding);
                break :blk .{ .value = try self.context.variable(slot), .safe = try self.access(slot, false) };
            },
            .dereference => |read| try self.readSingleBit(read.pointer),
            .comparison => |op| try self.comparison(op),
            .logical_operation => |op| blk: {
                const left = try self.expression(op.left);
                const right = try self.expression(op.right);
                const and_op = op.operator == .and_;
                const value = if (and_op) try self.context.select(left.value, right.value, .no) else try self.context.select(left.value, .yes, right.value);
                const right_safe = if (and_op) try self.context.select(left.value, right.safe, .yes) else try self.context.select(left.value, .yes, right.safe);
                break :blk .{ .value = value, .safe = try self.context.select(left.safe, right_safe, .no) };
            },
            else => error.UnsupportedTransformerNode,
        };
    }

    fn dispatch(self: Domain, id: graph.GlobalVirtualCallId, state: State) !State {
        const call = self.semantic.virtual_calls.items[@intFromEnum(id)];
        const handle = self.semantic.node(call.handle).content;
        if (handle != .binding_use) return error.UnsupportedTransformerNode;
        if (self.semantic.semanticType(self.semantic.binding(handle.binding_use).ty) != .virtual)
            return error.UnsupportedTransformerNode;
        const receiver = for (self.virtual_handles) |candidate| {
            if (candidate.binding == handle.binding_use) break candidate;
        } else return error.MissingVirtualReceiver;
        const method = for (self.virtual_methods) |candidate| {
            if (candidate.registry == call.safety_methods and candidate.method == call.method_index) break candidate;
        } else return error.MissingCallTransformer;
        const arguments = self.semantic.node(call.input).content;
        if (arguments != .struct_value_literal or arguments.struct_value_literal.assumed_fields.len != 0)
            return error.UnsupportedTransformerNode;
        const fields = arguments.struct_value_literal.fields;
        if (call.self_input_index >= fields.len or method.arity != receiver.regions.len + fields.len - 1)
            return error.UnsupportedTransformerNode;

        const allocator = self.context.allocator;
        const mapping = try allocator.alloc(?Slot, method.arity);
        defer allocator.free(mapping);
        for (receiver.regions, mapping[0..receiver.regions.len]) |region, *cell| cell.* = try self.bindingSlot(region);
        var next = receiver.regions.len;
        for (self.semantic.value_fields.items[fields.start..][0..fields.len], 0..) |field, index| {
            const arg = self.semantic.node(field.value).content;
            if (arg != .address_of) return error.UnsupportedTransformerNode;
            const addressed = self.semantic.node(arg.address_of).content;
            if (addressed != .binding_use) return error.UnsupportedTransformerNode;
            if (index == call.self_input_index) {
                if (addressed.binding_use != receiver.binding) return error.MissingVirtualReceiver;
                continue;
            }
            mapping[next] = try self.bindingSlot(addressed.binding_use);
            next += 1;
        }

        var ready = try self.context.select(
            try self.evidenceBit(receiver.live),
            try self.access(try self.coordinate(receiver.binding), false),
            .no,
        );
        // As with direct calls, the transformer currently describes value
        // changes, so an unchanged cell can still have been accessed.
        for (mapping) |cell| {
            ready = try self.context.select(ready, try self.callAccess(cell.?, true), .no);
        }
        const with_receiver = try self.apply(state, ready, &.{});
        return self.composeBoundCall(with_receiver, method.effect, mapping);
    }

    fn callAccess(self: Domain, slot: Slot, writable: bool) !decision.Formula {
        const readable = try self.access(slot, false);
        if (!writable) return readable;
        return self.context.select(readable, try self.access(slot, true), .no);
    }

    fn composeBoundCall(self: Domain, state: State, effect: Product, mapping: ?[]const ?Slot) !State {
        const bound = if (mapping) |coordinates|
            try effect.rebaseSparse(coordinates, self.footprint.len, self.context, self.arena)
        else
            effect;
        // A call can end caller snapshots. Publication of a new value must
        // never revive a snapshot captured before the call.
        for (self.value_observations) |observation| {
            if (!try bound.cannotRenewCell(observation.live, self.context))
                return error.InvalidEvidenceCoordinate;
        }
        for (self.custody_observations) |observation| {
            if (!try bound.cannotRenewCell(observation.live, self.context))
                return error.InvalidEvidenceCoordinate;
        }
        const returned = try state.then(bound, self.context, self.arena);
        return self.retireReservationChecks(returned, .{ .call = mapping });
    }

    const ResultTarget = struct {
        slot: Slot,
        ty: graph.GlobalTypeId,
        permission: decision.Formula,
        payload: ?Evidence.ChoicePayload = null,
        owner: ?graph.GlobalBindingId = null,
    };

    fn bindPreservedInput(
        self: Domain,
        cells: *std.AutoHashMapUnmanaged(Slot, Slot),
        initializers: *std.ArrayList(decision.Write),
        formal: Slot,
        actual: Slot,
    ) !?Slot {
        const allocator = self.context.allocator;
        const previous = try cells.getOrPut(allocator, actual);
        if (!previous.found_existing) {
            previous.value_ptr.* = formal;
            return actual;
        }
        // Specialize on equal inputs before projecting the duplicate.
        try initializers.append(allocator, .{
            .slot = formal,
            .value = try self.context.variable(previous.value_ptr.*),
        });
        return null;
    }

    fn directCall(self: Domain, state: State, call: @FieldType(graph.Node.Content, "function_call"), result: ?ResultTarget, discard_opaque_result: bool) !State {
        if (call.callee_value != null) return error.UnsupportedTransformerNode;
        if (@intFromEnum(call.callee) < self.semantic.functions.items.len) {
            const primitive = self.semantic.function(call.callee).safety_primitive;
            const semantics = @import("../primitives/registry.zig").forPrimitive(primitive);
            // A plain scalar frame cannot represent acquiring, checking,
            // or consuming the authorization carried by an address.
            if (semantics.value == .raw_storage or semantics.requires_storage_input != null or
                semantics.consumes_storage_input != null) return error.UnrepresentedStorageCapability;
        }
        const arguments = self.semantic.node(call.input).content;
        if (arguments != .struct_value_literal) return error.UnsupportedTransformerNode;
        // Resolution materializes selected assumptions as ordinary inputs.
        // The remaining lexical pool is not evaluated by the call.
        const fields = arguments.struct_value_literal.fields;
        const explicit = for (self.calls) |candidate| {
            if (candidate.callee == call.callee) break candidate;
        } else null;
        const resolved = explicit orelse if (self.procedure_summaries) |session|
            (try session.infer(call.callee)) orelse return error.MissingCallTransformer
        else
            return error.MissingCallTransformer;
        var effect = resolved.effect;
        {
            if (discard_opaque_result) {
                if (result != null or resolved.formal_count == null or resolved.result_storage != .plain or
                    (resolved.opaque_outputs.len == 0 and
                        !opaqueResultType(self.semantic, resolved.result_type orelse return error.UnsupportedTransformerNode)))
                    return error.UnsupportedTransformerNode;
            } else if (resolved.opaque_outputs.len != 0 or (result == null) != (resolved.result_type == null)) return error.UnsupportedTransformerNode;
            if (resolved.formal_count) |count| {
                if (fields.len != count) return error.UnsupportedTransformerNode;
                const allocator = self.context.allocator;
                const layout = try resolved.layout(self.semantic, 0);
                const origins_width = layout.width - layout.origins_start;
                const offsets = resolved.argument_origin_offsets;
                const result_origins = if (result) |target|
                    if (target.payload) |payload| self.originClasses(payload.binding) else if (target.owner) |owner| self.originClasses(owner) else &.{}
                else
                    &.{};
                if (resolved.result_origin_count != result_origins.len) return error.UnrepresentedObservation;
                const mapping = try allocator.alloc(?Slot, layout.width);
                defer allocator.free(mapping);
                @memset(mapping, null);
                var authority: decision.Formula = .yes;
                var constants: std.ArrayList(decision.Write) = .empty;
                defer constants.deinit(allocator);
                var scalar_snapshots: std.ArrayList(struct { formal: usize, actual: Slot }) = .empty;
                defer scalar_snapshots.deinit(allocator);
                var preserved_inputs: std.AutoHashMapUnmanaged(Slot, Slot) = .empty;
                defer preserved_inputs.deinit(allocator);
                for (self.semantic.value_fields.items[fields.start..][0..fields.len], mapping[0..count], 0..) |field, *out, argument_index| {
                    const argument = self.semantic.node(field.value).content;
                    if (std.mem.indexOfScalar(usize, resolved.owning_arguments, argument_index)) |owner_index| {
                        if (argument != .move_value) return error.UnsupportedTransformerNode;
                        const moved = self.semantic.node(argument.move_value).content;
                        if (moved != .binding_use or std.mem.indexOfScalar(graph.GlobalBindingId, self.custody, moved.binding_use) == null)
                            return error.UnsupportedTransformerNode;
                        const origins = self.originClasses(moved.binding_use);
                        const offset = if (offsets.len != 0) offsets[owner_index] else 0;
                        const end = if (offsets.len != 0) offsets[owner_index + 1] else 0;
                        if (end < offset or end > origins_width or origins.len != end - offset)
                            return error.UnrepresentedObservation;
                        const start = layout.origins_start + offset;
                        for (origins, mapping[start..][0..origins.len]) |origin, *actual| actual.* = origin;
                        out.* = try self.coordinate(moved.binding_use);
                        authority = try self.context.select(authority, try self.context.variable(out.*.?), .no);
                        authority = try self.context.select(authority, try self.access(out.*.?, false), .no);
                        authority = try self.context.select(authority, try self.access(out.*.?, true), .no);
                        continue;
                    }
                    const copied_bit = std.mem.indexOfScalar(usize, resolved.copied_bit_arguments, argument_index) != null;
                    if (copied_bit and argument == .binding_use) {
                        const ty = self.semantic.binding(argument.binding_use).ty;
                        if (!isSingleBit(self.semantic, ty))
                            return error.UnsupportedTransformerNode;
                        const slot = try self.coordinate(argument.binding_use);
                        try scalar_snapshots.append(allocator, .{ .formal = argument_index, .actual = slot });
                        authority = try self.context.select(authority, try self.access(slot, false), .no);
                        continue;
                    }
                    if (copied_bit and argument == .choice_literal) {
                        const value = try self.choiceValue(field.value, argument.choice_literal.choice_type);
                        try constants.append(allocator, .{ .slot = @enumFromInt(argument_index), .value = value.value });
                        authority = try self.context.select(authority, value.safe, .no);
                        continue;
                    }
                    const by_value = for (resolved.unsigned_fields) |projection| {
                        if (projection.argument == argument_index and projection.by_value) break true;
                    } else false;
                    switch (argument) {
                        .int_literal, .float_literal, .bool_literal, .char_literal => {
                            // A literal has no argument-evaluation effect. Its
                            // coordinate may be absent only if the relation
                            // and its obligations are independent of it.
                            if (by_value) return error.UnsupportedTransformerNode;
                            for (resolved.observations) |observation| {
                                if (observation.argument == argument_index) return error.UnsupportedTransformerNode;
                            }
                            for (resolved.unsigned_fields) |projection| {
                                if (projection.argument == argument_index) return error.UnsupportedTransformerNode;
                            }
                            if (argument == .bool_literal and copied_bit) {
                                try constants.append(allocator, .{
                                    .slot = @enumFromInt(argument_index),
                                    .value = if (argument.bool_literal) .yes else .no,
                                });
                            }
                            out.* = null;
                            continue;
                        },
                        else => {},
                    }
                    if (std.mem.indexOfScalar(usize, resolved.untracked_scalar_arguments, argument_index) != null) {
                        const ty = self.semantic.node(field.value).ty orelse return error.UnsupportedTransformerNode;
                        const readable = if (value_shape.isUnsignedRecord(self.semantic, ty)) blk: {
                            if (argument != .binding_use) return error.UnsupportedTransformerNode;
                            break :blk (try self.opaqueRecordBindingAccess(argument.binding_use)) orelse return error.UnsupportedTransformerNode;
                        } else (try self.opaqueUnsignedAccess(field.value)) orelse return error.UnsupportedTransformerNode;
                        if (try effect.referencesCell(@enumFromInt(argument_index), self.context, allocator))
                            return error.InvalidEvidenceCoordinate;
                        if (by_value) return error.InvalidEvidenceCoordinate;
                        for (resolved.observations) |observation| {
                            if (observation.argument == argument_index) return error.InvalidEvidenceCoordinate;
                        }
                        authority = try self.context.select(authority, readable, .no);
                        continue;
                    }
                    const read_only = for (resolved.observations) |observation| {
                        if (observation.argument == argument_index and observation.read_only) break true;
                    } else false;
                    if (read_only) continue; // Bound with its observation coordinate below.
                    const temporal_only = for (resolved.observations) |observation| {
                        if (observation.argument == argument_index and observation.field != null) break true;
                    } else false;
                    if (temporal_only) {
                        if (try effect.referencesCell(@enumFromInt(argument_index), self.context, allocator))
                            return error.UnsupportedTransformerNode;
                    }
                    out.* = switch (argument) {
                        .binding_use => |binding| blk: {
                            if (!by_value and std.mem.indexOfScalar(graph.GlobalBindingId, self.exact_referents, binding) == null)
                                return error.UnsupportedTransformerNode;
                            for (self.unsigned_cells) |cell| {
                                if (cell.binding != binding) continue;
                                const exported = for (resolved.unsigned_fields) |projection| {
                                    if (projection.argument == argument_index and projection.field == cell.field) break true;
                                } else false;
                                if (!exported and !temporal_only) return error.UnsupportedTransformerNode;
                            }
                            const record = self.semantic.binding(binding);
                            const ty = self.semantic.semanticType(record.ty);
                            if (by_value) {
                                if (record.mutability != .constant or ty == .pointer) return error.UnsupportedTransformerNode;
                            } else if (ty != .pointer or ty.pointer.mutability != .read_write) return error.UnsupportedTransformerNode;
                            break :blk try self.coordinate(binding);
                        },
                        .address_of => |id| blk: {
                            if (by_value) return error.UnsupportedTransformerNode;
                            if (borrowedField(self.semantic, field.value)) |projection| {
                                const observes_argument = for (resolved.observations) |observation| {
                                    if (observation.argument == argument_index and observation.field == null) break true;
                                } else false;
                                if (!observes_argument) return error.UnsupportedTransformerNode;
                                for (resolved.unsigned_fields) |scalar| {
                                    if (scalar.argument == argument_index) return error.UnsupportedTransformerNode;
                                }
                                if (try effect.referencesCell(@enumFromInt(argument_index), self.context, allocator))
                                    return error.UnsupportedTransformerNode;
                                const ty = self.semantic.semanticType(self.semantic.node(field.value).ty orelse return error.UnsupportedTransformerNode);
                                if (ty != .pointer or ty.pointer.mutability != .read_write)
                                    return error.UnsupportedTransformerNode;
                                break :blk try self.coordinate(projection.binding);
                            }
                            const referent = self.semantic.node(id).content;
                            if (referent != .binding_use or self.semantic.binding(referent.binding_use).mutability == .constant)
                                return error.UnsupportedTransformerNode;
                            if (!isSingleBit(self.semantic, self.semantic.binding(referent.binding_use).ty))
                                return error.UnsupportedTransformerNode;
                            break :blk try self.coordinate(referent.binding_use);
                        },
                        else => return error.UnsupportedTransformerNode,
                    };
                    // Effects do not yet carry a may-access footprint. A
                    // mutable argument can be read or written before return.
                    authority = try self.context.select(authority, try self.callAccess(out.*.?, !by_value), .no);
                    if (by_value) {
                        try scalar_snapshots.append(allocator, .{ .formal = argument_index, .actual = out.*.? });
                        out.* = null;
                    }
                }
                var observation_index = count;
                for (resolved.observations) |observation| {
                    const actual = self.semantic.value_fields.items[fields.start + observation.argument].value;
                    const argument = self.semantic.node(actual).content;
                    const formal: Slot = @enumFromInt(observation_index);
                    if (observation.read_only) {
                        if ((observation.field != null) != (observation.stored_reference or observation.initialized) or
                            (observation.stored_reference and observation.initialized) or
                            try effect.referencesCell(@enumFromInt(observation.argument), self.context, allocator) or
                            !try effect.preservesCell(formal, self.context))
                            return error.InvalidEvidenceCoordinate;
                        const ty = self.semantic.semanticType(self.semantic.node(actual).ty orelse return error.UnsupportedTransformerNode);
                        const receipt: ReceiptObservation = if (observation.field != null) blk: {
                            const base = self.semantic.node(forwardedReferenceOperand(self.semantic, actual)).content;
                            if (ty != .pointer or base != .binding_use) return error.UnrepresentedObservation;
                            const projection: BorrowedField = .{ .binding = base.binding_use, .field = observation.field.? };
                            if (observation.stored_reference) break :blk try self.storedReceipt(projection);
                            const backing = try self.findObservedBacking(projection.binding, projection.field);
                            break :blk .{
                                .storage = try self.coordinate(projection.binding),
                                .live = backing.live,
                                .enclosing = projection.binding,
                            };
                        } else switch (ty) {
                            .pointer => try self.receiptObservation(actual),
                            .virtual => try self.virtualReceipt(actual),
                            else => return error.UnsupportedTransformerNode,
                        };
                        const ready = if (ty == .virtual)
                            try self.liveObservationAccess(receipt)
                        else
                            try self.receiptAccess(receipt);
                        authority = try self.context.select(authority, ready, .no);
                        mapping[observation_index] = try self.bindPreservedInput(&preserved_inputs, &constants, formal, receipt.live);
                        observation_index += 1;
                        if (observation.initialized) {
                            const base = self.semantic.node(forwardedReferenceOperand(self.semantic, actual)).content.binding_use;
                            const backing = try self.findObservedBacking(base, observation.field);
                            const initialized = backing.initialized orelse return error.UnrepresentedObservation;
                            const cell: Slot = @enumFromInt(observation_index);
                            if (!try effect.preservesCell(cell, self.context)) return error.InvalidEvidenceCoordinate;
                            mapping[observation_index] = try self.bindPreservedInput(&preserved_inputs, &constants, cell, initialized);
                            observation_index += 1;
                        }
                        continue;
                    }
                    if (!try effect.cannotRenewCell(formal, self.context))
                        return error.InvalidEvidenceCoordinate;
                    const backing = if (borrowedField(self.semantic, actual)) |projection| blk: {
                        if (observation.field != null) return error.UnsupportedTransformerNode;
                        authority = try self.context.select(authority, try self.enclosingAccess(projection.binding, false), .no);
                        break :blk try self.findObservedBacking(projection.binding, projection.field);
                    } else blk: {
                        if (argument != .binding_use) return error.UnsupportedTransformerNode;
                        break :blk try self.findObservedBacking(argument.binding_use, observation.field);
                    };
                    if (backing.read_only_projection) return error.UnrepresentedObservation;
                    mapping[observation_index] = backing.live;
                    observation_index += 1;
                    if (observation.initialized) {
                        mapping[observation_index] = backing.initialized orelse return error.UnrepresentedObservation;
                        observation_index += 1;
                    }
                }
                if (resolved.unsigned_fields.len != 0) {
                    const actual_fields = try allocator.alloc([64]Slot, resolved.unsigned_fields.len);
                    defer allocator.free(actual_fields);
                    const widths = try allocator.alloc(usize, resolved.unsigned_fields.len);
                    defer allocator.free(widths);
                    var max_width: usize = 0;
                    for (resolved.unsigned_fields, actual_fields, widths) |formal, *actual, *width| {
                        const argument = self.semantic.value_fields.items[fields.start + formal.argument].value;
                        const cell: Evidence.UnsignedCell = if (formal.by_value)
                            .{ .binding = self.semantic.node(argument).content.binding_use, .field = formal.field }
                        else
                            try self.fieldCell(argument, formal.field, true);
                        if (!types.equal(self.semantic, formal.ty, try unsignedCellType(self.semantic, cell)))
                            return error.InvalidEvidenceCoordinate;
                        width.* = try unsignedWidth(self.semantic, formal.ty);
                        max_width = @max(max_width, width.*);
                        actual.* = try self.unsignedCells(cell, width.*);
                    }
                    var cursor = layout.scalar_start;
                    for (0..max_width) |bit| {
                        for (resolved.unsigned_fields, actual_fields, widths) |formal, *actual, width| {
                            if (bit >= width) continue;
                            if (formal.by_value) {
                                try scalar_snapshots.append(allocator, .{ .formal = cursor, .actual = actual[bit] });
                            } else {
                                mapping[cursor] = actual[bit];
                            }
                            cursor += 1;
                        }
                    }
                }
                if (result) |target| {
                    const storage_matches = switch (resolved.result_storage) {
                        .plain => target.payload == null and target.owner == null,
                        .owner => target.payload == null and target.owner != null,
                        .owning_choice => |variant| target.owner == null and
                            if (target.payload) |payload| payload.variant == variant else false,
                    };
                    if (!types.equal(self.semantic, resolved.result_type.?, target.ty) or !storage_matches)
                        return error.UnsupportedTransformerNode;
                    mapping[layout.result_start] = target.slot;
                    if (target.payload) |payload| {
                        // A direct result store cannot implicitly destroy an
                        // existing owner. The projected destination must be
                        // vacant before the call can bind its result cells.
                        authority = try self.context.select(try self.choiceVacant(payload), authority, .no);
                        mapping[layout.result_start + 1] = payload.initialized;
                        mapping[layout.result_start + 2] = payload.occupied;
                    }
                    if (target.owner) |owner| {
                        const occupied = try self.context.variable(target.slot);
                        authority = try self.context.select(try self.custodyVacant(owner, occupied), authority, .no);
                    }
                    for (result_origins, mapping[layout.origins_start - result_origins.len .. layout.origins_start]) |origin, *mapped| mapped.* = origin;
                    for (layout.result_start..layout.origins_start) |index| {
                        const slot: Slot = @enumFromInt(index);
                        if (try effect.readsEntry(slot, self.context, allocator))
                            return error.UnsupportedTransformerNode;
                    }
                } else if (resolved.result_storage != .plain) return error.UnsupportedTransformerNode;
                if (discard_opaque_result) {
                    const projected = try allocator.alloc(?Slot, layout.width);
                    defer allocator.free(projected);
                    for (projected, 0..) |*slot, index| slot.* = @enumFromInt(index);
                    for (layout.result_start..layout.origins_start) |index| {
                        if (try effect.readsEntry(@enumFromInt(index), self.context, allocator))
                            return error.UnsupportedTransformerNode;
                        projected[index] = null;
                    }
                    effect = try effect.projectCoordinates(projected, self.context, self.arena);
                }
                if (scalar_snapshots.items.len != 0) {
                    // Prefer live storage as the coordinate for the entry
                    // value. Copies observe it before the callee writes.
                    for (mapping, 0..) |actual, formal| {
                        if (actual) |slot| try preserved_inputs.put(allocator, slot, @enumFromInt(formal));
                    }
                    for (scalar_snapshots.items) |snapshot| {
                        mapping[snapshot.formal] = try self.bindPreservedInput(
                            &preserved_inputs,
                            &constants,
                            @enumFromInt(snapshot.formal),
                            snapshot.actual,
                        );
                    }
                }
                // The successful result is stored only after the callee runs.
                const authorized_entry = try self.apply(state, authority, &.{});
                const specialized = if (constants.items.len == 0) effect else blk: {
                    const initialize = try Product.fromTransformer(.{ .writes = constants.items }, self.context, self.arena);
                    const initialized = try initialize.then(effect, self.context, self.arena);
                    const projected = try allocator.alloc(?Slot, mapping.len);
                    defer allocator.free(projected);
                    for (projected, 0..) |*slot, index| slot.* = @enumFromInt(index);
                    for (constants.items) |constant| projected[@intFromEnum(constant.slot)] = null;
                    break :blk try initialized.projectCoordinates(projected, self.context, self.arena);
                };
                const returned = try self.composeBoundCall(authorized_entry, specialized, mapping);
                var completed = returned;
                if (resolved.owning_arguments.len != 0)
                    completed = try self.retirePublishedAddressObservers(completed);
                for (resolved.owning_arguments) |index| {
                    if (index >= count) return error.InvalidEvidenceCoordinate;
                    const moved = self.semantic.node(self.semantic.value_fields.items[fields.start + index].value).content.move_value;
                    const binding = self.semantic.node(moved).content.binding_use;
                    const occupied = try self.context.variable(mapping[index].?);
                    completed = try self.apply(completed, try self.custodyVacant(binding, occupied), &.{});
                    completed = try self.retireCustodyObservations(completed, binding, binding, .yes);
                }
                if (result) |target| {
                    const ready = if (target.payload) |payload|
                        try self.context.select(try self.choiceResultReady(payload), target.permission, .no)
                    else if (target.owner != null)
                        try self.context.select(try self.context.variable(target.slot), target.permission, .no)
                    else
                        target.permission;
                    return self.apply(completed, ready, &.{});
                }
                return completed;
            }
            if (self.custody_origins.len != 0 or resolved.result_origin_count != 0)
                return error.UnrepresentedObservation;
            if (fields.len != 0 or result != null or resolved.unsigned_fields.len != 0 or resolved.observations.len != 0) return error.UnsupportedTransformerNode;
            // Shared-coordinate calls have no substitution for checked
            // snapshots. They may retire observations, but cannot overwrite
            // the caller's proofs or revive the observations they describe.
            for (self.reservation_checks) |check| {
                if (!try effect.preservesCell(check.separated, self.context))
                    return error.InvalidEvidenceCoordinate;
                for (check.operands) |operand| {
                    const observation = self.receiptObservation(operand) catch continue;
                    if (observation.live == observation.storage) continue;
                    if (!try effect.cannotRenewCell(observation.live, self.context))
                        return error.InvalidEvidenceCoordinate;
                }
            }
            return self.composeBoundCall(state, effect, null);
        }
    }

    const ReservationChange = union(enum) {
        move: [2]Slot,
        generation: Slot,
        // Without a mapping the callee can access any represented storage.
        call: ?[]const ?Slot,
    };

    fn collectRetiredReservations(self: Domain, writes: *std.ArrayList(decision.Write), change: ReservationChange, when: decision.Formula) !void {
        for (self.reservation_checks) |check| {
            const affected = for (check.operands) |operand| {
                const observation = self.receiptObservation(operand) catch continue;
                if (change == .generation) {
                    if (observation.live == change.generation) break true;
                    continue;
                }
                // A saved reference is invalidated through its live bit.
                // A fresh address must also track replacement of its slot.
                if (change == .move and observation.live != observation.storage and observation.initialized == null) continue;
                const changed = switch (change) {
                    .generation => unreachable,
                    .call => |mapping| if (mapping) |slots|
                        std.mem.indexOfScalar(?Slot, slots, observation.storage) != null or
                            (observation.handle != null and std.mem.indexOfScalar(?Slot, slots, observation.handle) != null)
                    else
                        true,
                    .move => |slots| slots[0] == observation.storage or slots[1] == observation.storage,
                };
                if (changed) break true;
            } else false;
            if (!affected) continue;
            const value = if (when == .yes) .no else try self.context.select(when, .no, try self.context.variable(check.separated));
            try writes.append(self.context.allocator, .{ .slot = check.separated, .value = value });
        }
    }

    fn retireReservationChecks(self: Domain, state: State, change: ReservationChange) !State {
        var writes: std.ArrayList(decision.Write) = .empty;
        defer writes.deinit(self.context.allocator);
        try self.collectRetiredReservations(&writes, change, .yes);
        return self.applyRetirements(state, writes.items);
    }

    fn precedingStatement(self: Domain, consumer: graph.GlobalNodeId) ?graph.GlobalNodeId {
        const block = self.semantic.blocks.items[@intFromEnum(self.body)];
        const statements = self.semantic.node_refs.items[block.nodes.start..][0..block.nodes.len];
        const index = std.mem.indexOfScalar(graph.GlobalNodeId, statements, consumer) orelse return null;
        return if (index != 0) statements[index - 1] else null;
    }

    fn checkedRangeReturn(self: Domain, state: State, id: graph.GlobalNodeId) !State {
        // Unsupported operands must still be rejected. A
        // registered guard may abort; allowing an extra
        // normal outcome conservatively overapproximates
        // reachability in the address-independent frame.
        const ranges = checkedByteRanges(self.semantic, id) orelse return error.UnsupportedTransformerNode;
        for (ranges) |range| {
            if (!sameImmutableValue(self.semantic, range.address, range.address))
                return error.UnsupportedTransformerNode;
            const length = self.semantic.node(slotInitializer(self.semantic, self.body, id, range.length)).content;
            if (length != .int_literal) return error.UnsupportedTransformerNode;
        }
        var matched = false;
        var next = state;
        for (self.relocations) |relocation| {
            if (relocation.separation != .checked) continue;
            if (self.precedingStatement(relocation.statement) != id) continue;
            next = try self.apply(next, .yes, &.{.{ .slot = self.runtimeProof(relocation.statement).?, .value = .yes }});
            matched = true;
        }
        if (!matched) return error.UnsupportedTransformerNode;
        return next;
    }

    const ReceiptObservation = struct {
        storage: Slot,
        live: Slot,
        initialized: ?Slot = null,
        handle: ?Slot = null,
        enclosing: ?graph.GlobalBindingId = null,
    };

    fn receiptAccess(self: Domain, observation: ReceiptObservation) !decision.Formula {
        var ready = if (observation.enclosing) |binding|
            try self.enclosingAccess(binding, false)
        else
            try self.access(observation.storage, false);
        if (observation.handle) |handle|
            ready = try self.context.select(try self.access(handle, false), ready, .no);
        return self.context.select(try self.evidenceBit(observation.initialized), ready, .no);
    }

    fn liveObservationAccess(self: Domain, observation: ReceiptObservation) !decision.Formula {
        return self.context.select(try self.context.variable(observation.live), try self.receiptAccess(observation), .no);
    }

    fn liveBackingAccess(self: Domain, binding: graph.GlobalBindingId) !decision.Formula {
        const backing = try self.findObservedBacking(binding, null);
        return self.liveObservationAccess(.{
            .storage = try self.coordinate(binding),
            .live = backing.live,
            .initialized = backing.initialized,
        });
    }

    fn liveReceiptAccess(self: Domain, value: graph.GlobalNodeId) !decision.Formula {
        var operand = value;
        while (self.reinterpretedObservationBase(operand)) |base| operand = base;
        return self.liveObservationAccess(try self.receiptObservation(operand));
    }

    fn establishSlotReference(self: Domain, state: State, arguments: []const graph.ValueField) !State {
        const shape = @import("../primitives/registry.zig").AllocationSlotTransfer;
        var next = state;
        for (arguments, 0..) |argument, index| {
            const value = argument.value;
            const requires_live = for (shape.required_live_inputs) |path| {
                if (path.input_index == index) break true;
            } else false;
            if (requires_live) {
                next = try self.apply(next, try self.liveReceiptAccess(value), &.{});
                continue;
            }
            switch (index) {
                shape.raw_slot_input => next = try self.evaluateOpaqueRecord(next, value),
                shape.index_input => next = try self.evaluatePlainPayload(next, value),
                else => return error.UnsupportedTransformerNode,
            }
        }
        // The primitive can abort on bad bounds. Only returning executions
        // produce a slot, and establishment proves no occupant is initialized.
        return next;
    }

    fn captureVirtual(self: Domain, state: State, id: graph.GlobalVirtualizeId, ty: graph.GlobalTypeId) !State {
        const capture = self.semantic.virtualizes.items[@intFromEnum(id)];
        if (!types.equal(self.semantic, capture.virtual_type, ty) or capture.domains.len != 0)
            return error.MissingVirtualReceiver;
        // The semantic graph has already selected the implementation.
        // Construction evaluates the receiver without applying any method.
        return self.apply(state, try self.liveReceiptAccess(capture.value), &.{});
    }

    fn virtualReceipt(self: Domain, value: graph.GlobalNodeId) !ReceiptObservation {
        const node = self.semantic.node(value);
        const capture_id = switch (node.content) {
            .virtualize => |id| id,
            .binding_use => |binding| blk: {
                if (try self.custodyReceipt(binding)) |receipt| return receipt;
                if (self.findObservedBacking(binding, null) catch null) |backing|
                    return .{ .storage = try self.coordinate(binding), .live = backing.live };
                const local = self.semantic.binding(binding);
                if (local.mutability != .constant or local.deferred_initialization) return error.MissingVirtualReceiver;
                const initializer = local.initialization orelse return error.MissingVirtualReceiver;
                const capture = self.semantic.node(initializer).content;
                if (capture != .virtualize) return error.MissingVirtualReceiver;
                break :blk capture.virtualize;
            },
            else => return error.MissingVirtualReceiver,
        };
        const capture = self.semantic.virtualizes.items[@intFromEnum(capture_id)];
        if (capture.domains.len != 0 or !types.equal(self.semantic, capture.virtual_type, node.ty orelse return error.MissingVirtualReceiver))
            return error.MissingVirtualReceiver;
        const receiver = try self.receiptObservation(capture.value);
        // A lexical handle may outlive the generation it captured. A
        // current custody bit alone cannot validate that observation.
        if (node.content == .binding_use and receiver.live == receiver.storage)
            return error.UnrepresentedObservation;
        return receiver;
    }

    fn storedReceipt(self: Domain, projection: BorrowedField) !ReceiptObservation {
        const backing = try self.findObservation(projection.binding, projection.field, true);
        return .{
            .storage = try self.coordinate(projection.binding),
            .live = backing.live,
            .enclosing = projection.binding,
        };
    }

    // A trusted read-only view keeps its input's lifetime. This is
    // deliberately limited to observation, since its pointee type changes.
    fn unaryReadOnlyView(self: Domain, value: graph.GlobalNodeId) ?struct { function: graph.GlobalFunctionId, operand: graph.GlobalNodeId } {
        const call = resultCall(self.semantic, value) orelse return null;
        if (call.callee_value != null or @intFromEnum(call.callee) >= self.semantic.functions.items.len) return null;
        const function = self.semantic.function(call.callee);
        if (function.input.len != 1 or function.output.len != 1) return null;
        const input = self.semantic.node(call.input).content;
        if (input != .struct_value_literal or input.struct_value_literal.fields.len != 1) return null;
        const operand = self.semantic.value_fields.items[input.struct_value_literal.fields.start].value;
        const from = value_shape.describe(self.semantic, self.semantic.node(operand).ty orelse return null);
        const to = value_shape.describe(self.semantic, self.semantic.node(value).ty orelse return null);
        if (from != .reference or to != .reference or from.reference.mutability != .read_only or to.reference.mutability != .read_only)
            return null;
        return .{ .function = call.callee, .operand = operand };
    }

    fn reinterpretedObservationBase(self: Domain, value: graph.GlobalNodeId) ?graph.GlobalNodeId {
        const view = self.unaryReadOnlyView(value) orelse return null;
        var id = view.function;
        // A forwarding cycle cannot reach a primitive. Each productive
        // chain visits at most the number of registered functions.
        for (0..self.semantic.functions.items.len) |_| {
            const function = self.semantic.function(id);
            if (function.safety_primitive == .reinterpret_reference) return view.operand;
            if (function.safety_primitive != .none or function.flags.is_once or function.flags.is_c_abi or
                function.input_bindings.len != 1 or function.output_bindings.len != 1) return null;
            const body = self.semantic.blocks.items[@intFromEnum(function.body orelse return null)];
            if (body.nodes.len != 1) return null;
            const statement = self.semantic.node_refs.items[body.nodes.start];
            if (body.ret_val != null and body.ret_val != statement) return null;
            const node = self.semantic.node(statement).content;
            if (node != .assignment or node.assignment.binding != self.semantic.binding_refs.items[function.output_bindings.start])
                return null;
            const nested = self.unaryReadOnlyView(node.assignment.value) orelse return null;
            const operand = self.semantic.node(nested.operand).content;
            if (operand != .binding_use or operand.binding_use != self.semantic.binding_refs.items[function.input_bindings.start])
                return null;
            id = nested.function;
        }
        return null;
    }

    fn custodyReceipt(self: Domain, binding: graph.GlobalBindingId) !?ReceiptObservation {
        for (self.custody_observations) |observation| {
            if (observation.binding != binding) continue;
            const storage = try self.coordinate(observation.target);
            return .{
                .storage = storage,
                .live = observation.live,
                .initialized = storage,
                .handle = self.coordinate(binding) catch null,
            };
        }
        return null;
    }

    fn receiptObservation(self: Domain, value: graph.GlobalNodeId) !ReceiptObservation {
        const operand = forwardedReferenceOperand(self.semantic, value);
        const node = self.semantic.node(operand).content;
        if (node == .binding_use) {
            const binding = node.binding_use;
            if (try self.custodyReceipt(binding)) |receipt| return receipt;
            if (self.semantic.binding(binding).mutability != .constant) return error.UnrepresentedObservation;
            if (self.semantic.binding(binding).initialization) |initializer| {
                if (storedReferenceField(self.semantic, initializer)) |projection|
                    return self.storedReceipt(projection);
            }
            const backing = try self.findObservedBacking(binding, null);
            return .{ .storage = try self.coordinate(binding), .live = backing.live };
        }
        if (storedReferenceField(self.semantic, operand)) |projection|
            return self.storedReceipt(projection);
        if (borrowedField(self.semantic, operand)) |field| {
            const backing = try self.findObservedBacking(field.binding, field.field);
            return .{
                .storage = try self.coordinate(field.binding),
                .live = backing.live,
                .initialized = backing.initialized orelse return error.UnrepresentedObservation,
                .enclosing = field.binding,
            };
        }
        // A fresh address observes the owner currently in the lexical slot.
        const binding = freshCustodyTarget(self.semantic, self.custody, operand) orelse return error.UnrepresentedObservation;
        const storage = try self.coordinate(binding);
        return .{ .storage = storage, .live = storage };
    }

    fn checkedReservationReturn(self: Domain, state: State, statement: graph.GlobalNodeId, call: DirectCall, callee: graph.Function) !State {
        const proof = for (self.reservation_checks) |candidate| {
            if (candidate.statement == statement) break candidate;
        } else return error.UnrepresentedObservation;
        const registry = @import("../primitives/registry.zig");
        const arguments = explicitCallArguments(self.semantic, call, callee.input.len) orelse return error.UnsupportedTransformerNode;
        var ready: decision.Formula = .yes;
        for (registry.forPrimitive(callee.safety_primitive).required_live_inputs) |path| {
            if (path.projections.len != 0 or path.storage_domain != null or path.input_index >= arguments.len)
                return error.UnrepresentedObservation;
            const observation = try self.receiptObservation(arguments[path.input_index].value);
            ready = try self.context.select(try self.liveObservationAccess(observation), ready, .no);
        }
        // The local fact is available on normal return from the primitive.
        return self.apply(state, ready, &.{.{ .slot = proof.separated, .value = .yes }});
    }

    fn retainLiveReservationChecks(self: Domain, state: State) !State {
        var next = state;
        for (self.reservation_checks) |check| {
            var valid = try self.context.variable(check.separated);
            for (check.operands) |operand| {
                // A guard on an unreachable path may have unrepresented operands.
                const observation = self.receiptObservation(operand) catch {
                    valid = .no;
                    break;
                };
                valid = try self.context.select(try self.evidenceBit(observation.initialized), valid, .no);
                valid = try self.context.select(try self.context.variable(observation.live), valid, .no);
            }
            next = try self.apply(next, .yes, &.{.{ .slot = check.separated, .value = valid }});
        }
        return next;
    }

    fn runtimeProof(self: Domain, consumer: graph.GlobalNodeId) ?Slot {
        var index = self.runtime_proof_start;
        for (self.relocations) |relocation| {
            if (relocation.separation != .checked) continue;
            if (relocation.statement == consumer) return @enumFromInt(index);
            index += 1;
        }
        return null;
    }

    /// The two-argument primitive has no storage-domain effect. A
    /// storage-aware move needs a domain contract before it can lower here.
    fn relocateOpaqueSlots(self: Domain, state: State, statement: graph.GlobalNodeId, input_id: graph.GlobalNodeId) !State {
        const evidence = for (self.relocations) |candidate| {
            if (candidate.statement == statement) break candidate;
        } else return error.UnrepresentedObservation;
        const input = self.semantic.node(input_id).content;
        if (input != .struct_value_literal or input.struct_value_literal.assumed_fields.len != 0 or
            input.struct_value_literal.fields.len != 2) return error.UnsupportedTransformerNode;
        const fields = input.struct_value_literal.fields;
        const actuals = self.semantic.value_fields.items[fields.start..][0..2];
        var ready = try self.context.select(try self.evidenceBit(evidence.authority), try self.evidenceBit(evidence.relocatable), .no);
        const coordinates = [_]Slot{ evidence.source, evidence.destination, evidence.authority, evidence.relocatable };
        for (coordinates, 0..) |cell, index| {
            if (std.mem.indexOfScalar(Slot, coordinates[0..index], cell) != null) return error.UnprovedSeparation;
            try self.validateIndependentEvidenceSlot(cell, &.{});
        }
        var acquisitions: [2]EstablishedSlot = undefined;
        var backing_bindings: [2]graph.GlobalBindingId = undefined;
        for (actuals, &acquisitions, &backing_bindings) |argument, *slot, *binding| {
            const acquisition = slotAcquisition(self.semantic, self.body, statement, argument.value) orelse return error.UnresolvedReferenceTarget;
            const allocation = self.semantic.node(acquisition.allocation).content;
            if (allocation != .binding_use or self.semantic.binding(allocation.binding_use).mutability != .constant)
                return error.UnresolvedReferenceTarget;
            slot.* = acquisition;
            binding.* = allocation.binding_use;
            ready = try self.context.select(ready, try self.liveBackingAccess(binding.*), .no);
        }
        const separation = switch (evidence.separation) {
            .obligation => |cell| blk: {
                try self.validateIndependentEvidenceSlot(cell, &coordinates);
                break :blk try self.evidenceBit(cell);
            },
            .checked => blk: {
                if (self.precedingStatement(statement)) |check| {
                    if (checkedByteRanges(self.semantic, check) != null) {
                        const reference = self.semantic.semanticType(self.semantic.node(actuals[0].value).ty orelse return error.UnsupportedTransformerNode);
                        if (reference != .pointer or
                            !checkedSlotRanges(self.semantic, self.body, check, acquisitions, reference.pointer.child))
                            return error.UnprovedSeparation;
                        break :blk try self.context.variable(self.runtimeProof(statement).?);
                    }
                }
                break :blk try self.checkedBackingSeparation(backing_bindings, actuals[0].value);
            },
            .evaluated_indices => try self.separateIndexedSlots(actuals, backing_bindings, acquisitions),
            .partition => |cells| blk: {
                for (cells) |cell| {
                    try self.validateIndependentEvidenceSlot(cell.source, &coordinates);
                    try self.validateIndependentEvidenceSlot(cell.destination, &coordinates);
                }
                break :blk try Product.separatedRanges(cells, self.context);
            },
        };
        ready = try self.context.select(separation, ready, .no);
        var writes: [2]decision.Write = undefined;
        const move = try decision.Relation.custodyMoveEffect(evidence.source, evidence.destination, ready, &writes, self.context);
        var retired: std.ArrayList(decision.Write) = .empty;
        defer retired.deinit(self.context.allocator);
        try self.collectMovedStorageRetirements(&retired, .{ evidence.source, evidence.destination }, .yes);
        if (self.runtimeProof(statement)) |proof|
            try retired.append(self.context.allocator, .{ .slot = proof, .value = .no });
        const moved = try self.applyRetirements(try self.applyEffect(state, move), retired.items);
        return self.retainMovedDependencies(moved, evidence.dependencies, &coordinates);
    }

    fn checkedBackingSeparation(self: Domain, bindings: [2]graph.GlobalBindingId, pointer: graph.GlobalNodeId) !decision.Formula {
        if (bindings[0] == bindings[1]) return error.UnprovedSeparation;
        const ty = self.semantic.semanticType(self.semantic.node(pointer).ty orelse return error.UnsupportedTransformerNode);
        if (ty != .pointer or (types.sizeOf(self.semantic, ty.pointer.child) catch return error.UnprovedSeparation) == 0)
            return error.UnprovedSeparation;
        var separated: decision.Formula = .no;
        var represented = false;
        for (self.reservation_checks) |check| {
            const left = self.semantic.node(forwardedReferenceOperand(self.semantic, check.operands[0])).content;
            const right = self.semantic.node(forwardedReferenceOperand(self.semantic, check.operands[1])).content;
            if (left != .binding_use or right != .binding_use) continue;
            if (!((left.binding_use == bindings[0] and right.binding_use == bindings[1]) or
                (left.binding_use == bindings[1] and right.binding_use == bindings[0]))) continue;
            represented = true;
            separated = try self.context.select(try self.context.variable(check.separated), .yes, separated);
        }
        if (!represented) return error.UnprovedSeparation;
        return separated;
    }

    fn separateIndexedSlots(
        self: Domain,
        actuals: []const graph.ValueField,
        bindings: [2]graph.GlobalBindingId,
        slots: [2]EstablishedSlot,
    ) !decision.Formula {
        if (bindings[0] != bindings[1] or
            !stableIndexExpression(self.semantic, slots[0]) or !stableIndexExpression(self.semantic, slots[1]))
            return error.UnprovedSeparation;
        const adjacent = @import("lexical_forwarding.zig").consecutiveStatements;
        // The checked acquisitions may be adjacent to each other, with
        // the second immediately before the relocation.
        if (!(slots[0].uninterrupted and slots[1].uninterrupted) and
            !(slots[1].uninterrupted and adjacent(self.semantic, self.body, slots[0].evaluation, slots[1].evaluation)) and
            !(slots[0].uninterrupted and adjacent(self.semantic, self.body, slots[1].evaluation, slots[0].evaluation)))
            return error.UnprovedSeparation;
        const left_type = self.semantic.semanticType(self.semantic.node(actuals[0].value).ty orelse return error.UnsupportedTransformerNode);
        const right_type = self.semantic.semanticType(self.semantic.node(actuals[1].value).ty orelse return error.UnsupportedTransformerNode);
        if (left_type != .pointer or right_type != .pointer or
            !types.equal(self.semantic, left_type.pointer.child, right_type.pointer.child))
            return error.UnprovedSeparation;
        // Byte disjointness cannot distinguish the custody of zero-size values.
        if ((types.sizeOf(self.semantic, left_type.pointer.child) catch return error.UnprovedSeparation) == 0)
            return error.UnprovedSeparation;
        const equal = try self.comparison(.{ .operator = .equal, .left = slots[0].index.?, .right = slots[1].index.? });
        return self.context.select(equal.safe, try self.context.select(equal.value, .no, .yes), .no);
    }

    fn opaqueMove(self: Domain, state: State, consumer: graph.GlobalNodeId, call: DirectCall, callee: graph.Function) !State {
        const actuals = explicitCallArguments(self.semantic, call, callee.input.len) orelse return error.UnsupportedTransformerNode;
        const registry = @import("../primitives/registry.zig");
        const roles = registry.opaqueMoveOperands(callee.safety_primitive, actuals.len) orelse return error.UnsupportedTransformerNode;
        if (roles.owner + 1 != actuals.len) return error.UnsupportedTransformerNode;

        const destination_value = actuals[roles.destination].value;
        const moved_value = actuals[roles.owner].value;
        const destination = try self.indirectCustodyTarget(destination_value, .read_write);
        const anchor_input = roles.storage orelse
            return self.custodyMove(state, destination orelse return error.UnsupportedTransformerNode, moved_value);
        const anchor = self.semantic.node(actuals[anchor_input].value).content;
        const moved = self.semantic.node(moved_value).content;
        if (anchor != .binding_use or moved != .move_value) return error.UnsupportedTransformerNode;
        const source = self.semantic.node(moved.move_value).content;
        if (source != .binding_use) return error.UnsupportedTransformerNode;
        var projection: ?Evidence.OpaqueRetention = null;
        for (self.opaque_retention) |item| {
            if (item.anchor != anchor.binding_use or item.source != source.binding_use or
                item.destination != (if (destination) |target| @as(?graph.GlobalBindingId, target.binding) else null)) continue;
            if (projection != null) return error.InvalidEvidenceCoordinate;
            projection = item;
        }
        const retention = projection orelse return error.UnrepresentedObservation;

        if (retention.index) |indices| {
            if (indices.written != null and destination == null) return error.InvalidEvidenceCoordinate;
            const backing = try self.findObservedBacking(anchor.binding_use, null);
            var usable = try self.evidenceBit(backing.live);
            const written = if (indices.written) |index| index else capture: {
                const slot = establishedSlot(self.semantic, self.body, consumer, destination_value, anchor.binding_use) orelse
                    return error.UnresolvedReferenceTarget;
                if (!slot.uninterrupted) return error.UnresolvedReferenceTarget;
                // Within this uninterrupted fragment the anchor and backing
                // still describe the observation evaluated by establishment.
                usable = try self.context.select(
                    try self.liveBackingAccess(anchor.binding_use),
                    try self.liveReceiptAccess(slot.anchor orelse return error.UnrepresentedObservation),
                    .no,
                );
                break :capture slot.index.?;
            };
            const ready = try self.apply(state, usable, &.{});
            const abstract = indices.resident;
            if ((destination == null) != (abstract != null)) return error.InvalidEvidenceCoordinate;
            if (abstract == indices.write or indices.write == indices.other_vacant or abstract == indices.other_vacant)
                return error.InvalidEvidenceCoordinate;
            const coordinates = [3]Slot{ indices.write, indices.other_vacant, abstract orelse indices.write };
            const reserved = coordinates[0..if (abstract == null) 2 else 3];
            for (reserved) |slot| try self.validateIndependentEvidenceSlot(slot, &.{});
            const authorized_entry = try self.apply(ready, try self.evidenceBit(indices.write), &.{});
            const moved_state = try self.moveIntoProjectedSlot(authorized_entry, destination, abstract, moved_value, source.binding_use, indices.queried, written, indices.other_vacant);
            return self.retainMovedDependencies(moved_state, retention.dependencies, reserved);
        }
        const moved_state = try self.custodyMove(state, destination orelse return error.UnsupportedTransformerNode, moved_value);
        return self.retainMovedDependencies(moved_state, retention.dependencies, &.{});
    }

    fn retainMovedDependencies(self: Domain, state: State, dependencies: []const decision.Relation.Dependency, reserved: []const Slot) !State {
        if (dependencies.len == 0) return state;
        try self.validateRetention(dependencies, reserved);
        const effect = try Product.retention(dependencies, self.context, self.arena);
        return state.then(effect, self.context, self.arena);
    }

    fn moveIntoProjectedSlot(
        self: Domain,
        state: State,
        destination: ?CustodyTarget,
        resident: ?Slot,
        moved: graph.GlobalNodeId,
        source: graph.GlobalBindingId,
        queried: graph.GlobalNodeId,
        written: graph.GlobalNodeId,
        other_vacant: Slot,
    ) !State {
        const comparison_result = try self.comparison(.{ .operator = .equal, .left = queried, .right = written });
        const checked = try self.apply(state, comparison_result.safe, &.{});
        const matching = try self.applyEffect(checked, .{ .returns = comparison_result.value });
        if (std.mem.indexOfScalar(graph.GlobalBindingId, self.custody, source) == null)
            return error.UnrepresentedObservation;
        const source_slot = try self.coordinate(source);
        const writable = if (destination) |target| target.ready else .yes;
        var authority = try self.context.select(writable, try self.access(source_slot, false), .no);
        authority = try self.context.select(authority, try self.access(source_slot, true), .no);
        const into_slot = if (destination) |target|
            try self.custodyMove(matching, target, moved)
        else blk: {
            var writes: [2]decision.Write = undefined;
            const move = try decision.Relation.custodyMoveEffect(source_slot, resident.?, authority, &writes, self.context);
            const transferred = try self.applyEffect(matching, move);
            break :blk try self.retireMovedStorage(transferred, .{ source_slot, resident.? }, .yes);
        };

        const separate = try self.applyEffect(checked, .{ .returns = try self.context.select(comparison_result.value, .no, .yes) });
        const ready = try self.context.select(authority, try self.context.select(try self.evidenceBit(other_vacant), try self.context.variable(source_slot), .no), .no);
        const consumed = try self.apply(separate, ready, &.{
            .{ .slot = source_slot, .value = .no },
            .{ .slot = other_vacant, .value = .no },
        });
        const retired = try self.retireMovedStorage(consumed, .{ source_slot, other_vacant }, .yes);
        return into_slot.join(retired, self.context, self.arena);
    }

    fn validateIndependentEvidenceSlot(self: Domain, slot: Slot, reserved: []const Slot) !void {
        for (self.value_observations) |observation| {
            if (observation.live == slot) return error.InvalidEvidenceCoordinate;
        }
        try self.validateIndependentEvidenceSlotExceptObservation(slot, reserved);
    }

    fn validateIndependentEvidenceSlotExceptObservation(self: Domain, slot: Slot, reserved: []const Slot) !void {
        if (std.mem.indexOfScalar(Slot, reserved, slot) != null) return error.InvalidEvidenceCoordinate;
        for (self.observed_backings) |backing| {
            if (slot == backing.live or slot == backing.initialized) return error.InvalidEvidenceCoordinate;
        }
        try self.validateDependencySlot(slot);
    }

    fn validateRetention(self: Domain, dependencies: []const decision.Relation.Dependency, reserved: []const Slot) !void {
        const Role = enum { value, domain };
        const allocator = self.context.allocator;
        var roles: std.AutoHashMapUnmanaged(Slot, Role) = .empty;
        defer roles.deinit(allocator);
        for (dependencies) |dependency| {
            const slots = [_]Slot{ dependency.value, dependency.domain };
            for (slots, [_]Role{ .value, .domain }) |slot, role| {
                const entry = try roles.getOrPut(allocator, slot);
                if (entry.found_existing) {
                    if (entry.value_ptr.* != role) return error.InvalidEvidenceCoordinate;
                } else {
                    try self.validateIndependentEvidenceSlot(slot, reserved);
                    entry.value_ptr.* = role;
                }
            }
        }
    }

    fn validateDependencySlot(self: Domain, slot: Slot) !void {
        if (self.bindingAt(@intFromEnum(slot)) != null or @intFromEnum(slot) >= self.unsigned_start)
            return error.InvalidEvidenceCoordinate;
        for (self.authority) |permission| {
            if (permission.read == slot or permission.write == slot) return error.InvalidEvidenceCoordinate;
        }
        for (self.custody_observations) |observation| {
            if (observation.live == slot) return error.InvalidEvidenceCoordinate;
        }
        for (self.references) |reference| {
            if (reference.live == slot) return error.InvalidEvidenceCoordinate;
        }
        for (self.virtual_handles) |handle| {
            if (handle.live == slot) return error.InvalidEvidenceCoordinate;
        }
    }

    fn lifecycleProjection(self: Domain, pointer: graph.GlobalNodeId, consumer: ?graph.GlobalNodeId) ?Evidence.ObservedBacking {
        const node = self.semantic.node(pointer).content;
        const address = if (node == .binding_use) address: {
            const binding = self.semantic.binding(node.binding_use);
            // A mutable handle needs local evidence that its initializer
            // still identifies the evaluated target.
            if (binding.deferred_initialization) return null;
            if (binding.mutability == .constant) break :address binding.initialization orelse return null;
            break :address @import("lexical_forwarding.zig").initializerBeforeUse(
                self.semantic,
                self.body,
                consumer orelse return null,
                node.binding_use,
            ) orelse return null;
        } else pointer;
        const field = borrowedField(self.semantic, address) orelse return null;
        const ty = self.semantic.semanticType(self.semantic.node(address).ty orelse return null);
        if (ty != .pointer or ty.pointer.mutability != .read_write) return null;
        for (self.observed_backings) |backing| {
            if (backing.binding == field.binding and backing.field == field.field and backing.initialized != null and !backing.read_only_projection)
                return backing;
        }
        return null;
    }

    fn enclosingAccess(self: Domain, binding: graph.GlobalBindingId, write: bool) !decision.Formula {
        const base = try self.coordinate(binding);
        var permission = try self.access(base, false);
        if (write) permission = try self.context.select(permission, try self.access(base, true), .no);
        if (self.findObservedBacking(binding, null) catch null) |enclosing| {
            permission = try self.context.select(try self.evidenceBit(enclosing.initialized), permission, .no);
            permission = try self.context.select(try self.evidenceBit(enclosing.live), permission, .no);
        }
        return permission;
    }

    fn lifecycleAccess(self: Domain, pointer: graph.GlobalNodeId, backing: Evidence.ObservedBacking, write: bool) !decision.Formula {
        var permission = try self.enclosingAccess(backing.binding, write);
        const operand = self.semantic.node(pointer).content;
        if (operand == .binding_use) {
            if (self.coordinate(operand.binding_use) catch null) |handle|
                permission = try self.context.select(try self.access(handle, false), permission, .no);
        }
        return permission;
    }

    fn updateLifecycle(self: Domain, state: State, pointer: graph.GlobalNodeId, backing: Evidence.ObservedBacking, initialize: bool) !State {
        const cell = backing.initialized.?;
        const permission = try self.lifecycleAccess(pointer, backing, true);
        const safe = if (initialize) permission else try self.context.select(try self.evidenceBit(cell), permission, .no);
        const live: decision.Write = .{ .slot = backing.live, .value = .no };
        const occupancy: decision.Write = .{ .slot = cell, .value = if (initialize) .yes else .no };
        const writes = if (@intFromEnum(cell) < @intFromEnum(backing.live))
            [2]decision.Write{ occupancy, live }
        else
            [2]decision.Write{ live, occupancy };
        const updated = try self.apply(state, safe, &writes);
        return self.retireReservationChecks(updated, .{ .generation = backing.live });
    }

    fn destructorArgument(self: Domain, input_id: graph.GlobalNodeId) !graph.GlobalNodeId {
        const input = self.semantic.node(input_id).content;
        if (input != .struct_value_literal or input.struct_value_literal.fields.len != 1 or
            input.struct_value_literal.assumed_fields.len != 0) return error.UnsupportedTransformerNode;
        return self.semantic.value_fields.items[input.struct_value_literal.fields.start].value;
    }

    fn destructorReceiver(self: Domain, input_id: graph.GlobalNodeId) !CustodyTarget {
        const receiver = try self.destructorArgument(input_id);
        return (try self.indirectCustodyTarget(receiver, .read_write)) orelse error.UnsupportedTransformerNode;
    }

    fn destroyCustody(self: Domain, state: State, target: CustodyTarget, conditional: bool) !State {
        const slot = try self.coordinate(target.binding);
        const occupied = try self.context.variable(slot);
        const permission = try self.context.select(target.ready, try self.access(slot, true), .no);
        const safe = try self.context.select(occupied, permission, if (conditional) .yes else .no);
        const retired = try self.retireCustodyObservations(state, target.binding, target.binding, occupied);
        const cleared = try self.apply(retired, safe, &.{.{ .slot = slot, .value = .no }});
        const origins = self.originClasses(target.binding);
        if (origins.len == 0) return cleared;
        var next = cleared;
        for (origins) |origin| next = try self.apply(next, .yes, &.{.{ .slot = origin, .value = .no }});
        return next;
    }

    fn cleanupCustody(self: Domain, state: State, cleanup_id: graph.GlobalAutoDeinitId) !State {
        const cleanup = self.semantic.auto_deinits.items[@intFromEnum(cleanup_id)];
        const binding = cleanup.ownerBinding() orelse return error.UnsupportedTransformerNode;
        if (cleanup.storage != .binding) return error.UnsupportedTransformerNode;
        for (self.choice_payloads) |choice| {
            if (choice.binding != binding) continue;
            const occupied = try self.context.variable(choice.occupied);
            // A vacant payload has no cleanup effects. An occupied payload
            // needs a destructor effect before it can leave the frame.
            return self.apply(state, try self.context.select(occupied, .no, .yes), &.{});
        }
        if (std.mem.indexOfScalar(graph.GlobalBindingId, self.custody, binding) == null)
            return error.UnsupportedTransformerNode;
        const slot = try self.coordinate(binding);
        const occupied = try self.context.variable(slot);
        const empty = try self.context.select(occupied, .no, .yes);
        if (cleanup.fields.len == 0 and cleanup.self_field_index == 0) {
            if (cleanup.deinit_fn) |destructor| {
                if (emptyDestructor(self.semantic, destructor)) {
                    const input = cleanup.input orelse return self.apply(state, empty, &.{});
                    const receiver = self.destructorReceiver(input) catch |err| switch (err) {
                        error.UnsupportedTransformerNode => return self.apply(state, empty, &.{}),
                        else => return err,
                    };
                    if (receiver.binding != binding) return error.UnsupportedTransformerNode;
                    return try self.destroyCustody(state, receiver, true);
                }
            }
        }
        return try self.apply(state, empty, &.{});
    }

    fn replaceCustody(self: Domain, state: State, node: graph.GlobalNodeId) !State {
        const plan = try replacement_plan.plan(self.semantic, node);
        const write = self.semantic.node(plan.write).content;
        if (write == .pointer_assignment) {
            if (self.lifecycleProjection(write.pointer_assignment.pointer, node)) |backing| {
                const cleanup = self.semantic.auto_deinits.items[@intFromEnum(plan.cleanup)];
                const initializer = self.semantic.binding(plan.prepared).initialization orelse return error.UnsupportedTransformerNode;
                if (cleanup.fields.len != 0 or cleanup.self_field_index != 0 or !emptyDestructor(self.semantic, cleanup.deinit_fn orelse return error.UnsupportedTransformerNode) or
                    !isClosedPreparation(self.semantic, initializer))
                    return error.UnsupportedTransformerNode;
                return self.updateLifecycle(state, write.pointer_assignment.pointer, backing, true);
            }
        }
        const destination: CustodyTarget = switch (write) {
            .assignment => |assign| .{ .binding = assign.binding },
            .pointer_assignment => |assign| try self.indirectCustodyTarget(assign.pointer, .read_write) orelse return error.UnsupportedTransformerNode,
            else => return error.UnsupportedTransformerNode,
        };
        if (std.mem.indexOfScalar(graph.GlobalBindingId, self.custody, destination.binding) == null or
            std.mem.indexOfScalar(graph.GlobalBindingId, self.local_owners, plan.prepared) == null)
            return error.UnsupportedTransformerNode;

        const initializer = self.semantic.binding(plan.prepared).initialization orelse return error.UnsupportedTransformerNode;
        const captured = try self.apply(state, destination.ready, &.{});
        const prepared = try self.custodyMove(captured, .{ .binding = plan.prepared }, initializer);
        const cleaned = if (write == .assignment)
            try self.cleanupCustody(prepared, plan.cleanup)
        else blk: {
            const cleanup = self.semantic.auto_deinits.items[@intFromEnum(plan.cleanup)];
            if (cleanup.fields.len != 0 or cleanup.self_field_index != 0) return error.UnsupportedTransformerNode;
            const destructor = cleanup.deinit_fn orelse return error.UnsupportedTransformerNode;
            const input = self.semantic.node(cleanup.input orelse return error.UnsupportedTransformerNode).content;
            if (input != .struct_value_literal or input.struct_value_literal.fields.len != 1 or
                input.struct_value_literal.assumed_fields.len != 0) return error.UnsupportedTransformerNode;
            if (!emptyDestructor(self.semantic, destructor))
                return error.UnsupportedTransformerNode;
            // The plan binds cleanup and commit to the destination
            // evaluated before the RHS. Do not re-read its observation.
            break :blk try self.destroyCustody(prepared, .{ .binding = destination.binding }, true);
        };
        const committed = try self.custodyMove(cleaned, .{ .binding = destination.binding }, plan.result);
        const selected = destination.observation orelse return committed;
        return self.apply(committed, .yes, &.{.{ .slot = selected, .value = .yes }});
    }

    pub fn transfer(self: Domain, action: flow_mod.Flow.Block.Action, edge: flow_mod.Flow.Edge, state: State) anyerror!?State {
        // Prefix violations remain at this header, even if execution never
        // reaches the next operation.
        if (!state.hasNormalReturn()) return null;
        switch (action) {
            .none => return state,
            .leave_scope => |block| {
                const scope = self.semantic.blocks.items[@intFromEnum(block)];
                const statements = self.semantic.node_refs.items[scope.nodes.start..][0..scope.nodes.len];
                if (scope.ret_val) |value| {
                    // Flow already executed an in-list result before cleanup.
                    const ordinal = std.mem.indexOfScalar(graph.GlobalNodeId, statements, value) orelse
                        return error.UnsupportedTransformerNode;
                    for (statements[ordinal + 1 ..]) |tail| {
                        if (self.semantic.node(tail).content != .auto_deinit_binding)
                            return error.UnsupportedTransformerNode;
                    }
                }
                const allocator = self.context.allocator;
                var retired: std.ArrayList(decision.Write) = .empty;
                defer retired.deinit(allocator);
                var safe: decision.Formula = .yes;
                for (statements) |id| {
                    const node = self.semantic.node(id).content;
                    if (node != .binding_declaration or
                        std.mem.indexOfScalar(graph.GlobalBindingId, self.local_owners, node.binding_declaration) == null) continue;
                    const occupied = try self.context.variable(try self.coordinate(node.binding_declaration));
                    safe = try self.context.select(occupied, .no, safe);
                }
                for (self.case_owners) |case_id| {
                    const case = self.semantic.switch_cases.items[@intFromEnum(case_id)];
                    if (case.body != block) continue;
                    const occupied = try self.context.variable(try self.coordinate(case.payload_binding.?));
                    safe = try self.context.select(occupied, .no, safe);
                }
                for (self.choice_payloads[self.explicit_choice_payloads..]) |choice| {
                    for (statements) |id| {
                        const node = self.semantic.node(id).content;
                        if (node != .binding_declaration or node.binding_declaration != choice.binding) continue;
                        const occupied = try self.context.variable(choice.occupied);
                        safe = try self.context.select(occupied, .no, safe);
                        break;
                    }
                }
                for (self.custody_observations) |local| {
                    for (statements) |id| {
                        const node = self.semantic.node(id).content;
                        if (node != .binding_declaration or node.binding_declaration != local.binding) continue;
                        try retired.append(allocator, .{ .slot = local.live, .value = .no });
                        break;
                    }
                }
                // These coordinates belong to this lexical activation.
                // A receipt that escaped carries its own authorization.
                for (self.storage_authorizations) |authorization| {
                    for (statements) |id| {
                        const node = self.semantic.node(id).content;
                        if (node != .binding_declaration or node.binding_declaration != authorization.binding) continue;
                        try retired.appendSlice(allocator, &.{
                            .{ .slot = try self.coordinate(authorization.binding), .value = .no },
                            .{ .slot = authorization.live, .value = .no },
                            .{ .slot = authorization.available, .value = .no },
                        });
                        break;
                    }
                }
                std.mem.sortUnstable(decision.Write, retired.items, {}, struct {
                    fn lessThan(_: void, left: decision.Write, right: decision.Write) bool {
                        return @intFromEnum(left.slot) < @intFromEnum(right.slot);
                    }
                }.lessThan);
                if (safe != .yes or retired.items.len != 0) return try self.apply(state, safe, retired.items);
                return state;
            },
            .switch_value => |id| {
                const selection = self.semantic.switches.items[@intFromEnum(id)];
                const scrutinee = try self.matchChoice(selection.expression);
                return try self.apply(state, scrutinee.tag.safe, &.{});
            },
            .switch_case => |test_case| {
                const selection = self.semantic.switches.items[@intFromEnum(test_case.selection)];
                const arm = self.semantic.switch_cases.items[@intFromEnum(test_case.case)];
                const scrutinee = try self.matchChoice(selection.expression);
                const variant = try variantBit(scrutinee.variants, arm.variant);
                // No arm body runs along the unmatched chain, so the slot
                // still holds the tag read at switch entry.
                const passes = if ((variant == .yes) == (edge.outcome == .matched))
                    scrutinee.tag.value
                else
                    try self.context.select(scrutinee.tag.value, .no, .yes);
                const next = try self.applyEffect(state, .{ .returns = passes });
                if (next.isBottom()) return null;
                if (edge.outcome != .matched) return next;
                if (arm.payload_binding) |target| {
                    const payload = scrutinee.owner orelse return error.UnsupportedTransformerNode;
                    if (payload.variant == arm.variant) {
                        if (arm.payload_mode != .move) return error.UnsupportedTransformerNode;
                        return try self.moveChoicePayload(next, payload, target);
                    }
                    if (std.mem.indexOfScalar(graph.GlobalBindingId, self.plain_payloads, target) == null)
                        return error.UnsupportedTransformerNode;
                    const destination: decision.Write = .{ .slot = try self.coordinate(target), .value = .yes };
                    const vacant = try self.choiceVacant(payload);
                    switch (arm.payload_mode) {
                        .value => return try self.apply(next, vacant, &.{destination}),
                        .move => {
                            const source = try self.coordinate(payload.binding);
                            const initialized: decision.Write = .{ .slot = payload.initialized, .value = .no };
                            const ready = try self.context.select(vacant, try self.access(source, true), .no);
                            const bound = try self.apply(next, ready, &.{initialized});
                            return try self.apply(bound, .yes, &.{destination});
                        },
                        else => return error.UnsupportedTransformerNode,
                    }
                }
                if (scrutinee.owner) |payload| {
                    if (payload.variant == arm.variant) return error.UnsupportedTransformerNode;
                }
                return next;
            },
            .condition => |condition| {
                if (condition.choice_test == null) {
                    if (try self.opaqueCallComparison(state, condition.expression)) |evaluated|
                        return evaluated;
                }
                const paths = if (condition.choice_test != null)
                    try self.exactCondition(try self.choicePredicate(condition))
                else
                    try self.conditionPaths(condition.expression);
                const next = try self.applyEffect(state, .{
                    .returns = if (edge.outcome == .matched) paths.passes else paths.fails,
                    .violates = paths.violates,
                });
                return if (next.isBottom()) null else next;
            },
            .statement => |id| switch (self.semantic.node(id).content) {
                .binding_declaration => |binding| {
                    const declaration = self.semantic.binding(binding);
                    if (declaration.deferred_initialization) return error.UnsupportedTransformerNode;
                    const initializer = declaration.initialization orelse return error.UnsupportedTransformerNode;
                    if (std.mem.indexOfScalar(graph.GlobalBindingId, self.local_owners, binding) != null)
                        return try self.custodyMove(state, .{ .binding = binding }, initializer);
                    if (self.lifecycleProjection(initializer, id)) |backing| {
                        if (borrowedField(self.semantic, initializer) == null) return error.UnsupportedTransformerNode;
                        return try self.apply(state, try self.lifecycleAccess(initializer, backing, false), &.{});
                    }
                    if (unsignedCellIndex(self.unsigned_cells, .{ .binding = binding }) != null)
                        return try self.storeUnsigned(state, .{ .binding = binding }, initializer, .yes);
                    if (std.mem.indexOfScalar(graph.GlobalBindingId, self.unsigned_locals, binding) != null)
                        return try self.storeUnsigned(state, .{ .binding = binding }, initializer, .yes);
                    if (self.isOpaqueUnsignedRecordLocal(binding))
                        return try self.storeOpaqueValue(state, binding, initializer, .yes);
                    if (self.isOpaqueUnsignedLocal(binding)) {
                        if (resultCall(self.semantic, initializer)) |call| {
                            if (producesStorageAuthorization(self.semantic, call))
                                return try self.acquireStorage(state, binding, call);
                        }
                        return try self.storeOpaqueValue(state, binding, initializer, .yes);
                    }
                    if (std.mem.indexOfScalar(graph.GlobalBindingId, self.scalar_locals, binding) != null) {
                        for (self.choice_payloads[self.explicit_choice_payloads..]) |choice| {
                            if (choice.binding == binding) return try self.packChoice(state, choice, initializer, .yes);
                        }
                        if (value_shape.plainBinaryChoice(self.semantic, declaration.ty) != null)
                            return try self.storeChoice(state, try self.coordinate(binding), declaration.ty, initializer, .yes);
                        const value = try self.expression(initializer);
                        return try self.apply(state, value.safe, &.{.{ .slot = try self.coordinate(binding), .value = value.value }});
                    }
                    for (self.custody_observations) |observation| {
                        if (observation.binding == binding)
                            return try self.bindCustodyObservation(state, observation, initializer, .yes);
                    }
                    if (self.semantic.semanticType(declaration.ty) == .pointer) {
                        if (allocationSlotArguments(self.semantic, initializer)) |arguments| {
                            // Existing tracked reference cells require a value
                            // write. Lexical consumers resolve this separate
                            // untracked binding through its initialization.
                            if ((self.coordinate(binding) catch null) != null) return error.UnrepresentedObservation;
                            return try self.establishSlotReference(state, arguments);
                        }
                    }
                    if (declaration.mutability == .constant) {
                        if (storedReferenceField(self.semantic, initializer)) |projection| {
                            const receipt = try self.storedReceipt(projection);
                            return try self.apply(state, try self.receiptAccess(receipt), &.{});
                        }
                    }
                    const value = self.semantic.node(initializer).content;
                    if (value == .virtualize)
                        return try self.captureVirtual(state, value.virtualize, declaration.ty);
                    return error.UnsupportedTransformerNode;
                },
                .assignment => |assign| return try self.assignment(state, assign.binding, assign.value),
                .pointer_assignment => |assign| {
                    const pointer = self.semantic.node(assign.pointer);
                    if (pointer.content == .address_of) {
                        const place = self.semantic.node(pointer.content.address_of).content;
                        if (place == .struct_field_access) {
                            const base = self.semantic.node(place.struct_field_access.value).content;
                            if (base == .binding_use) {
                                const ty = self.semantic.semanticType(pointer.ty orelse return error.UnsupportedTransformerNode);
                                if (ty != .pointer or ty.pointer.mutability != .read_write) return error.UnsupportedTransformerNode;
                                if (try self.writeOwnerScalar(state, base.binding_use, place.struct_field_access.field_index, assign.value)) |written|
                                    return written;
                            }
                        }
                    }
                    if (borrowedField(self.semantic, assign.pointer)) |field| {
                        const reference = self.semantic.semanticType(self.semantic.node(assign.pointer).ty orelse return error.UnsupportedTransformerNode);
                        if (reference != .pointer or reference.pointer.mutability != .read_write)
                            return error.UnsupportedTransformerNode;
                        const cell: Evidence.UnsignedCell = .{ .binding = field.binding, .field = field.field };
                        if (unsignedCellIndex(self.unsigned_cells, cell) == null) return error.UnresolvedReferenceTarget;
                        return try self.storeUnsigned(state, cell, assign.value, try self.enclosingAccess(field.binding, true));
                    }
                    if (try self.indirectCustodyTarget(assign.pointer, .read_write)) |target|
                        return try self.custodyMove(state, target, assign.value);
                    const target = try self.pointerTarget(assign.pointer, true);
                    const pointee = self.semantic.semanticType(pointer.ty.?).pointer.child;
                    const value = if (types.isBuiltin(self.semantic, pointee, .Bool))
                        try self.expression(assign.value)
                    else
                        try self.choiceValue(assign.value, pointee);
                    const safe = try self.context.select(value.safe, try self.authorized(target, true), .no);
                    const yes = [_]decision.Write{.{ .slot = target.when_true, .value = value.value }};
                    const no = [_]decision.Write{.{ .slot = target.when_false, .value = value.value }};
                    const allocator = self.context.allocator;
                    if (target.selector == .no or target.when_false == target.when_true)
                        return try self.apply(state, safe, &no);
                    const effect = try decision.Transformer.branch(target.selector, .{ .writes = &yes }, .{ .writes = &no }, self.context, allocator);
                    defer allocator.free(effect.writes);
                    return try self.apply(state, safe, effect.writes);
                },
                .struct_field_store => |assign| {
                    if (freshCustodyTarget(self.semantic, self.custody, assign.struct_ptr)) |owner| {
                        const ty = self.semantic.semanticType(self.semantic.node(assign.struct_ptr).ty.?);
                        if (ty.pointer.mutability != .read_write) return error.UnsupportedTransformerNode;
                        if (try self.writeOwnerScalar(state, owner, assign.field_index, assign.value)) |written|
                            return written;
                    }
                    const cell = try self.fieldCell(assign.struct_ptr, assign.field_index, true);
                    const slot = try self.coordinate(cell.binding);
                    const permission = try self.context.select(try self.access(slot, false), try self.access(slot, true), .no);
                    return try self.storeUnsigned(state, cell, assign.value, permission);
                },
                .replacement => return try self.replaceCustody(state, id),
                .auto_deinit_binding => |cleanup_id| return try self.cleanupCustody(state, cleanup_id),
                .function_call => |call| {
                    if (call.callee_value == null and @intFromEnum(call.callee) < self.semantic.functions.items.len) {
                        const callee = self.semantic.function(call.callee);
                        const semantics = @import("../primitives/registry.zig").forPrimitive(callee.safety_primitive);
                        if (semantics.requires_storage_input) |input|
                            return try self.observeStorageAuthorization(state, call, input);
                        if (semantics.normal_return_fact) |check| switch (check) {
                            .disjoint_byte_ranges => return try self.checkedRangeReturn(state, id),
                            .disjoint_allocations => return try self.checkedReservationReturn(state, id, call, callee),
                        };
                        switch (callee.safety_primitive) {
                            .establish_inherited_storage => return try self.consumeInheritedStorage(state, call, semantics.consumes_storage_input.?),
                            .trusted_opaque_move, .trusted_opaque_move_in => return try self.opaqueMove(state, id, call, callee),
                            .trusted_opaque_relocate => return try self.relocateOpaqueSlots(state, id, call.input),
                            else => {},
                        }
                        if (emptyDestructor(self.semantic, call.callee)) {
                            const receiver = try self.destructorArgument(call.input);
                            if (self.lifecycleProjection(receiver, id)) |backing|
                                return try self.updateLifecycle(state, receiver, backing, false);
                            return try self.destroyCustody(state, try self.destructorReceiver(call.input), false);
                        }
                    }
                    return try self.directCall(state, call, null, false);
                },
                .virtual_call => |call| return try self.dispatch(call, state),
                .return_statement => |ret| {
                    if (ret.expression != null or ret.cleanup.len != 0) return error.UnsupportedTransformerNode;
                    return state;
                },
                .abort_statement => return null,
                else => return error.UnsupportedTransformerNode,
            },
        }
    }

    pub fn covers(self: Domain, left: State, right: State) !bool {
        return left.covers(right, self.context);
    }

    pub fn include(self: Domain, left: *State, right: State) !void {
        left.* = try left.join(right, self.context, self.arena);
    }

    pub fn release(_: Domain, _: State) void {}
};

// Dense materialization lets the graph tests compare complete relations.
fn infer(
    semantic: *const graph.GlobalSemanticGraph,
    body: graph.GlobalBlockId,
    bindings: []const graph.GlobalBindingId,
    context: *decision.Context,
    cancellation: Cancellation,
) !?decision.Relation {
    return inferWithCalls(semantic, body, bindings, &.{}, context, cancellation);
}

fn inferWithCalls(
    semantic: *const graph.GlobalSemanticGraph,
    body: graph.GlobalBlockId,
    bindings: []const graph.GlobalBindingId,
    calls: []const ResolvedCall,
    context: *decision.Context,
    cancellation: Cancellation,
) !?decision.Relation {
    return inferWithEvidence(semantic, body, bindings, calls, .{}, context, cancellation);
}

fn inferWithEvidence(
    semantic: *const graph.GlobalSemanticGraph,
    body: graph.GlobalBlockId,
    bindings: []const graph.GlobalBindingId,
    calls: []const ResolvedCall,
    evidence: Evidence,
    context: *decision.Context,
    cancellation: Cancellation,
) !?decision.Relation {
    var arena = std.heap.ArenaAllocator.init(context.allocator);
    defer arena.deinit();
    const inferred = (try inferProduct(semantic, body, bindings, calls, evidence, context, arena.allocator(), cancellation)) orelse return null;
    const footprint = try arena.allocator().alloc(Slot, inferred.width);
    for (footprint, 0..) |*slot, index| slot.* = @enumFromInt(index);
    return try inferred.effect.materialize(footprint, context, arena.allocator());
}

/// Analyze mutually recursive bodies with either shared coordinates
/// or exact, explicitly bound formal cells.
fn inferGroup(
    semantic: *const graph.GlobalSemanticGraph,
    bindings: []const graph.GlobalBindingId,
    members: []const GroupMember,
    results: []decision.Relation,
    context: *decision.Context,
    cancellation: Cancellation,
) !void {
    if (members.len != results.len) return error.InvalidRecursiveGroup;
    const allocator = context.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const storage = arena.allocator();
    const summaries = try storage.alloc(ResolvedCall, results.len);
    try inferSummaryGroup(semantic, bindings, members, summaries, context, storage, cancellation);
    for (summaries, results) |summary, *result| {
        const width = (try summary.layout(semantic, bindings.len)).width;
        const footprint = try allocator.alloc(Slot, width);
        defer allocator.free(footprint);
        for (footprint, 0..) |*slot, index| slot.* = @enumFromInt(index);
        result.* = try summary.effect.materialize(footprint, context, storage);
    }
}

test "safety transformer computes a fixed point directly over the semantic graph" {
    const a = std.testing.allocator;
    var semantic: graph.GlobalSemanticGraph = .{};
    defer semantic.deinit(a);
    const source: @FieldType(graph.Node, "source") = .{ .file_index = 0, .offset = 0 };
    const bool_type: graph.GlobalTypeId = @enumFromInt(0);
    const flag: graph.GlobalBindingId = @enumFromInt(0);
    const output: graph.GlobalBindingId = @enumFromInt(1);
    try semantic.types.append(a, .{ .builtin = .Bool });
    for (0..2) |_| try semantic.bindings.append(a, .{
        .name = .{ .start = 0, .len = 0 },
        .source = source,
        .ty = bool_type,
        .mutability = .variable,
    });
    try semantic.nodes.appendSlice(a, &.{
        .{ .source = source, .ty = bool_type, .content = .{ .binding_use = flag } },
        .{ .source = source, .ty = bool_type, .content = .{ .bool_literal = false } },
        .{ .source = source, .ty = null, .content = .{ .assignment = .{ .binding = output, .value = @enumFromInt(0) } } },
        .{ .source = source, .ty = null, .content = .{ .assignment = .{ .binding = flag, .value = @enumFromInt(1) } } },
        .{ .source = source, .ty = null, .content = .{ .while_statement = .{ .condition = @enumFromInt(0), .body = @enumFromInt(1) } } },
    });
    try semantic.node_refs.appendSlice(a, &.{ @enumFromInt(4), @enumFromInt(2), @enumFromInt(3) });
    try semantic.blocks.appendSlice(a, &.{
        .{ .nodes = .{ .start = 0, .len = 1 } },
        .{ .nodes = .{ .start = 1, .len = 2 } },
    });

    var context: decision.Context = .{ .allocator = a };
    defer context.deinit();
    const result = (try infer(&semantic, @enumFromInt(0), &.{ flag, output }, &context, .{})).?;
    const Valuation = struct {
        entry: u2,
        exit: u2,

        pub fn read(self: @This(), slot: Slot) bool {
            const index = @intFromEnum(slot);
            std.debug.assert(index % 3 != 1);
            const value = if (index % 3 == 0) self.entry else self.exit;
            return value & (@as(u2, 1) << @as(u1, @intCast(index / 3))) != 0;
        }
    };
    for (0..4) |raw_entry| for (0..4) |raw_exit| {
        const values: Valuation = .{ .entry = @intCast(raw_entry), .exit = @intCast(raw_exit) };
        var concrete = values.entry;
        while (concrete & 1 != 0) concrete = 2;
        try std.testing.expectEqual(concrete == values.exit, context.evaluate(result.returns, values));
        try std.testing.expect(!context.evaluate(result.violates, values));
    };
    // Resolve the same update through a real direct call node.
    try semantic.nodes.append(a, .{ .source = source, .ty = null, .content = .{ .struct_value_literal = .{ .fields = .{ .start = 0, .len = 0 } } } });
    const callee: graph.GlobalFunctionId = @enumFromInt(0);
    semantic.nodes.items[3].content = .{ .function_call = .{ .callee = callee, .input = @enumFromInt(5) } };
    try std.testing.expectError(error.MissingCallTransformer, infer(&semantic, @enumFromInt(0), &.{ flag, output }, &context, .{}));
    const flag_slot: Slot = @enumFromInt(0);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const call_effect = try Product.fromTransformer(.{ .writes = &.{.{ .slot = flag_slot, .value = .no }} }, &context, arena.allocator());
    const called = try inferWithCalls(&semantic, @enumFromInt(0), &.{ flag, output }, &.{.{ .callee = callee, .effect = call_effect }}, &context, .{});
    try std.testing.expectEqualDeep(result, called.?);
    const inferred = (try inferProduct(&semantic, @enumFromInt(0), &.{ flag, output }, &.{.{ .callee = callee, .effect = call_effect }}, .{}, &context, arena.allocator(), .{})).?;
    try std.testing.expectEqual(@as(usize, 2), inferred.width);
    try std.testing.expectEqualDeep(result, try inferred.effect.materialize(&.{ flag_slot, @enumFromInt(1) }, &context, arena.allocator()));

    semantic.nodes.items[4].content.while_statement.condition = @enumFromInt(6);
    try semantic.nodes.append(a, .{ .source = source, .ty = bool_type, .content = .{ .bool_literal = true } });
    const fault = decision.Relation{ .violates = .yes };
    const failing = (try inferWithCalls(&semantic, @enumFromInt(0), &.{ flag, output }, &.{.{ .callee = callee, .effect = try Product.fromRelation(fault, &.{}, &context, arena.allocator()) }}, &context, .{})).?;
    try std.testing.expectEqualDeep(fault, failing);

    // A formal cell is now bound to the exact lexical argument from the
    // graph, while the output cell remains framed in the caller.
    try semantic.nodes.append(a, .{ .source = source, .ty = null, .content = .{ .address_of = @enumFromInt(0) } });
    try semantic.value_fields.append(a, .{ .name = .{ .start = 0, .len = 0 }, .value = @enumFromInt(7) });
    semantic.nodes.items[5].content.struct_value_literal.fields.len = 1;
    semantic.nodes.items[4].content.while_statement.condition = @enumFromInt(0);
    const formal = call_effect;
    const instantiated = try inferWithCalls(&semantic, @enumFromInt(0), &.{ flag, output }, &.{.{
        .callee = callee,
        .effect = formal,
        .formal_count = 1,
    }}, &context, .{});
    try std.testing.expectEqualDeep(result, instantiated.?);

    semantic.nodes.items[3].content = .{ .binding_use = flag };
    try std.testing.expectError(error.UnsupportedTransformerNode, infer(&semantic, @enumFromInt(0), &.{ flag, output }, &context, .{}));
}

test "safety transformer semantic graph indirect writes select the exact target per entry" {
    const a = std.testing.allocator;
    var semantic: graph.GlobalSemanticGraph = .{};
    defer semantic.deinit(a);
    const source: @FieldType(graph.Node, "source") = .{ .file_index = 0, .offset = 0 };
    const bool_type: graph.GlobalTypeId = @enumFromInt(0);
    const pointer_type: graph.GlobalTypeId = @enumFromInt(1);
    const first: graph.GlobalBindingId = @enumFromInt(0);
    const second: graph.GlobalBindingId = @enumFromInt(1);
    const ptr: graph.GlobalBindingId = @enumFromInt(2);
    try semantic.types.appendSlice(a, &.{ .{ .builtin = .Bool }, .{ .pointer = .{ .child = bool_type, .mutability = .read_write } } });
    for ([_]graph.GlobalTypeId{ bool_type, bool_type, pointer_type }) |ty| try semantic.bindings.append(a, .{
        .name = .{ .start = 0, .len = 0 },
        .source = source,
        .ty = ty,
        .mutability = .variable,
    });
    try semantic.nodes.appendSlice(a, &.{
        .{ .source = source, .ty = pointer_type, .content = .{ .binding_use = ptr } },
        .{ .source = source, .ty = bool_type, .content = .{ .binding_use = first } },
        .{ .source = source, .ty = pointer_type, .content = .{ .address_of = @enumFromInt(1) } },
        .{ .source = source, .ty = bool_type, .content = .{ .dereference = .{ .pointer = @enumFromInt(2), .ty = bool_type, .pointer_type = pointer_type } } },
        .{ .source = source, .ty = null, .content = .{ .pointer_assignment = .{ .pointer = @enumFromInt(0), .value = @enumFromInt(3) } } },
    });
    try semantic.node_refs.append(a, @enumFromInt(4));
    try semantic.blocks.append(a, .{ .nodes = .{ .start = 0, .len = 1 } });
    var context: decision.Context = .{ .allocator = a };
    defer context.deinit();
    const bindings = [_]graph.GlobalBindingId{ first, second, ptr };
    try std.testing.expectError(error.UnresolvedReferenceTarget, infer(&semantic, @enumFromInt(0), &bindings, &context, .{}));
    const actual = (try inferWithEvidence(&semantic, @enumFromInt(0), &bindings, &.{}, .{ .references = &.{.{
        .binding = ptr,
        .targets = .{ first, second },
    }} }, &context, .{})).?;
    const Valuation = struct {
        entry: u3,
        exit: u3,
        pub fn read(self: @This(), slot: Slot) bool {
            const index = @intFromEnum(slot);
            const value = if (index % 3 == 0) self.entry else self.exit;
            return value & (@as(u3, 1) << @as(u2, @intCast(index / 3))) != 0;
        }
    };
    for (0..8) |raw| {
        const entry: u3 = @intCast(raw);
        const expected = if (entry & 4 == 0) entry else (entry & ~@as(u3, 2)) | ((entry & 1) << 1);
        for (0..8) |result| {
            try std.testing.expectEqual(expected == result, context.evaluate(actual.returns, Valuation{ .entry = entry, .exit = @intCast(result) }));
        }
    }

    const saved: graph.GlobalBindingId = @enumFromInt(3);
    try semantic.bindings.append(a, .{ .name = .{ .start = 0, .len = 0 }, .source = source, .ty = pointer_type, .mutability = .variable });
    try semantic.nodes.appendSlice(a, &.{
        .{ .source = source, .ty = null, .content = .{ .assignment = .{ .binding = saved, .value = @enumFromInt(0) } } },
        .{ .source = source, .ty = null, .content = .{ .assignment = .{ .binding = ptr, .value = @enumFromInt(2) } } },
        .{ .source = source, .ty = pointer_type, .content = .{ .binding_use = saved } },
        .{ .source = source, .ty = null, .content = .{ .pointer_assignment = .{ .pointer = @enumFromInt(7), .value = @enumFromInt(3) } } },
    });
    try semantic.node_refs.appendSlice(a, &.{ @enumFromInt(5), @enumFromInt(6), @enumFromInt(8) });
    semantic.blocks.items[0].nodes = .{ .start = 1, .len = 3 };
    const updated = (try inferWithEvidence(&semantic, @enumFromInt(0), &.{ first, second, ptr, saved }, &.{}, .{
        .references = &.{
            .{ .binding = ptr, .targets = .{ first, second } },
            // Deliberately reverse the encoding for the snapshot slot.
            .{ .binding = saved, .targets = .{ second, first } },
        },
    }, &context, .{})).?;
    const Snapshot = struct {
        entry: u4,
        exit: u4,
        pub fn read(self: @This(), slot: Slot) bool {
            const index = @intFromEnum(slot);
            const value = if (index % 3 == 0) self.entry else self.exit;
            return value & (@as(u4, 1) << @as(u2, @intCast(index / 3))) != 0;
        }
    };
    for (0..16) |raw| {
        const entry: u4 = @intCast(raw);
        const cells = entry & 3;
        const expected = if (entry & 4 == 0) cells | 8 else (cells & 1) | ((cells & 1) << 1);
        for (0..16) |result|
            try std.testing.expectEqual(expected == result, context.evaluate(updated.returns, Snapshot{ .entry = entry, .exit = @intCast(result) }));
    }

    const checked = (try inferWithEvidence(&semantic, @enumFromInt(0), &.{ first, second, ptr, saved }, &.{}, .{
        .extra_slots = 3,
        .references = &.{
            .{ .binding = ptr, .targets = .{ first, second }, .live = @enumFromInt(4) },
            .{ .binding = saved, .targets = .{ second, first }, .live = @enumFromInt(5) },
        },
        .authority = &.{.{ .binding = second, .write = @enumFromInt(6) }},
    }, &context, .{})).?;
    const Checked = struct {
        entry: u7,
        exit: u7,
        pub fn read(self: @This(), slot: Slot) bool {
            const index = @intFromEnum(slot);
            std.debug.assert(index % 3 != 1);
            const bits = if (index % 3 == 0) self.entry else self.exit;
            return bits & (@as(u7, 1) << @as(u3, @intCast(index / 3))) != 0;
        }
    };
    for (0..128) |raw| {
        const entry: u7 = @intCast(raw);
        const goes_to_second = entry & 4 != 0;
        const live = entry & 16 != 0;
        const allowed = live and (!goes_to_second or entry & 64 != 0);
        const cells = entry & 3;
        const expected = (if (goes_to_second) (cells & 1) | ((cells & 1) << 1) else cells | 8) | 48 | (entry & 64);
        try std.testing.expectEqual(!allowed, context.evaluate(checked.violates, Checked{ .entry = entry, .exit = 0 }));
        for (0..128) |result| {
            try std.testing.expectEqual(allowed and expected == result, context.evaluate(checked.returns, Checked{ .entry = entry, .exit = @intCast(result) }));
        }
    }
}

test "safety transformer semantic graph virtual dispatch keeps handle and receiver evidence separate" {
    const a = std.testing.allocator;
    var semantic: graph.GlobalSemanticGraph = .{};
    defer semantic.deinit(a);
    const source: @FieldType(graph.Node, "source") = .{ .file_index = 0, .offset = 0 };
    const scalar: graph.GlobalTypeId = @enumFromInt(0);
    const erased: graph.GlobalTypeId = @enumFromInt(1);
    const handle: graph.GlobalBindingId = @enumFromInt(0);
    const region: graph.GlobalBindingId = @enumFromInt(1);
    try semantic.types.appendSlice(a, &.{ .{ .builtin = .Bool }, .{ .virtual = scalar } });
    for ([_]graph.GlobalTypeId{ erased, scalar }) |ty| try semantic.bindings.append(a, .{
        .name = .{ .start = 0, .len = 0 },
        .source = source,
        .ty = ty,
        .mutability = .variable,
    });
    try semantic.nodes.appendSlice(a, &.{
        .{ .source = source, .ty = erased, .content = .{ .binding_use = handle } },
        .{ .source = source, .ty = null, .content = .{ .address_of = @enumFromInt(0) } },
        .{ .source = source, .ty = null, .content = .{ .struct_value_literal = .{ .fields = .{ .start = 0, .len = 1 } } } },
        .{ .source = source, .ty = null, .content = .{ .virtual_call = @enumFromInt(0) } },
    });
    try semantic.value_fields.append(a, .{ .name = .{ .start = 0, .len = 0 }, .value = @enumFromInt(1) });
    try semantic.node_refs.append(a, @enumFromInt(3));
    try semantic.blocks.append(a, .{ .nodes = .{ .start = 0, .len = 1 } });
    const registry: graph.GlobalVirtualRegistryId = @enumFromInt(2);
    try semantic.virtual_calls.append(a, .{
        .handle = @enumFromInt(0),
        .input = @enumFromInt(2),
        .self_input_index = 0,
        .method_index = 1,
        .method_count = 2,
        .method_name = .{ .start = 0, .len = 0 },
        .input_type = erased,
        .output_type = scalar,
        .self_permission = .read_write,
        .safety_methods = registry,
    });
    var context: decision.Context = .{ .allocator = a };
    defer context.deinit();
    const slot: Slot = @enumFromInt(0);
    var storage = std.heap.ArenaAllocator.init(a);
    defer storage.deinit();
    const arena = storage.allocator();
    const keep: Product = .{};
    const clear = try Product.fromTransformer(.{ .writes = &.{.{ .slot = slot, .value = .no }} }, &context, arena);
    const outcomes = try keep.join(clear, &context, arena);
    const effect = try Product.publishContract(clear, .yes, outcomes, &context, arena);
    var evidence: Evidence = .{
        .extra_slots = 3,
        .virtual_handles = &.{.{ .binding = handle, .regions = &.{region}, .live = @enumFromInt(2) }},
        .authority = &.{
            .{ .binding = handle, .read = @enumFromInt(3) },
            .{ .binding = region, .write = @enumFromInt(4) },
        },
    };
    try std.testing.expectError(error.MissingCallTransformer, inferWithEvidence(&semantic, @enumFromInt(0), &.{ handle, region }, &.{}, evidence, &context, .{}));
    evidence.virtual_methods = &.{.{ .registry = registry, .method = 1, .effect = effect, .arity = 1 }};
    const relation = (try inferWithEvidence(&semantic, @enumFromInt(0), &.{ handle, region }, &.{}, evidence, &context, .{})).?;
    const Valuation = struct {
        entry: u5,
        exit: u5,
        pub fn read(self: @This(), coordinate: Slot) bool {
            const index = @intFromEnum(coordinate);
            const bits = if (index % 3 == 0) self.entry else self.exit;
            return bits & (@as(u5, 1) << @as(u3, @intCast(index / 3))) != 0;
        }
    };
    for (0..32) |index| {
        const entry: u5 = @intCast(index);
        const ready = entry & 28 == 28;
        try std.testing.expectEqual(!ready, context.evaluate(relation.violates, Valuation{ .entry = entry, .exit = 0 }));
        for (0..32) |raw| {
            const exit: u5 = @intCast(raw);
            try std.testing.expectEqual(ready and (exit == entry or exit == entry & ~@as(u5, 2)), context.evaluate(relation.returns, Valuation{ .entry = entry, .exit = exit }));
        }
    }
}

test "safety transformer infers mutually recursive semantic graph bodies" {
    const a = std.testing.allocator;
    var semantic: graph.GlobalSemanticGraph = .{};
    defer semantic.deinit(a);
    const source: @FieldType(graph.Node, "source") = .{ .file_index = 0, .offset = 0 };
    const boolean: graph.GlobalTypeId = @enumFromInt(0);
    const flag: graph.GlobalBindingId = @enumFromInt(0);
    const output: graph.GlobalBindingId = @enumFromInt(1);
    const first: graph.GlobalFunctionId = @enumFromInt(2);
    const second: graph.GlobalFunctionId = @enumFromInt(9);
    try semantic.types.append(a, .{ .builtin = .Bool });
    for (0..2) |_| try semantic.bindings.append(a, .{
        .name = .{ .start = 0, .len = 0 },
        .source = source,
        .ty = boolean,
        .mutability = .variable,
    });
    try semantic.nodes.appendSlice(a, &.{
        .{ .source = source, .ty = boolean, .content = .{ .binding_use = flag } },
        .{ .source = source, .ty = boolean, .content = .{ .bool_literal = false } },
        .{ .source = source, .ty = boolean, .content = .{ .bool_literal = true } },
        .{ .source = source, .ty = null, .content = .{ .struct_value_literal = .{ .fields = .{ .start = 0, .len = 0 } } } },
        .{ .source = source, .ty = null, .content = .{ .assignment = .{ .binding = flag, .value = @enumFromInt(1) } } },
        .{ .source = source, .ty = null, .content = .{ .assignment = .{ .binding = output, .value = @enumFromInt(2) } } },
        .{ .source = source, .ty = null, .content = .{ .function_call = .{ .callee = first, .input = @enumFromInt(3) } } },
        .{ .source = source, .ty = null, .content = .{ .function_call = .{ .callee = second, .input = @enumFromInt(3) } } },
        .{ .source = source, .ty = null, .content = .{ .if_statement = .{ .condition = @enumFromInt(0), .then_block = @enumFromInt(1), .else_block = null } } },
    });
    try semantic.node_refs.appendSlice(a, &.{ @enumFromInt(8), @enumFromInt(4), @enumFromInt(7), @enumFromInt(6), @enumFromInt(5) });
    try semantic.blocks.appendSlice(a, &.{
        .{ .nodes = .{ .start = 0, .len = 1 } },
        .{ .nodes = .{ .start = 1, .len = 2 } },
        .{ .nodes = .{ .start = 3, .len = 2 } },
    });
    var context: decision.Context = .{ .allocator = a };
    defer context.deinit();
    var results: [2]decision.Relation = undefined;
    try inferGroup(&semantic, &.{ flag, output }, &.{
        .{ .function = first, .body = @enumFromInt(0) },
        .{ .function = second, .body = @enumFromInt(2) },
    }, &results, &context, .{});
    const Valuation = struct {
        entry: u2,
        exit: u2,
        pub fn read(self: @This(), slot: Slot) bool {
            const index = @intFromEnum(slot);
            const bits = if (index % 3 == 0) self.entry else self.exit;
            return bits & (@as(u2, 1) << @as(u1, @intCast(index / 3))) != 0;
        }
    };
    for (0..4) |raw| {
        const entry: u2 = @intCast(raw);
        for (0..4) |raw_exit| {
            const exit: u2 = @intCast(raw_exit);
            const input: Valuation = .{ .entry = entry, .exit = exit };
            try std.testing.expectEqual(exit == (if (entry & 1 != 0) @as(u2, 2) else entry), context.evaluate(results[0].returns, input));
            try std.testing.expectEqual(exit == 2, context.evaluate(results[1].returns, input));
            for (results) |result| try std.testing.expect(!context.evaluate(result.violates, input));
        }
    }

    // Re-run the same recursion with distinct coordinate layouts. The
    // second callee expects output before flag, while the first expects
    // flag before output.
    try semantic.nodes.appendSlice(a, &.{
        .{ .source = source, .ty = boolean, .content = .{ .binding_use = output } },
        .{ .source = source, .ty = null, .content = .{ .address_of = @enumFromInt(0) } },
        .{ .source = source, .ty = null, .content = .{ .address_of = @enumFromInt(9) } },
        .{ .source = source, .ty = null, .content = .{ .struct_value_literal = .{ .fields = .{ .start = 0, .len = 2 } } } },
        .{ .source = source, .ty = null, .content = .{ .struct_value_literal = .{ .fields = .{ .start = 2, .len = 2 } } } },
    });
    for ([_]u32{ 10, 11, 11, 10 }) |node|
        try semantic.value_fields.append(a, .{ .name = .{ .start = 0, .len = 0 }, .value = @enumFromInt(node) });
    semantic.nodes.items[6].content.function_call.input = @enumFromInt(12);
    semantic.nodes.items[7].content.function_call.input = @enumFromInt(13);
    var mapped: [2]decision.Relation = undefined;
    try inferGroup(&semantic, &.{}, &.{
        .{ .function = first, .body = @enumFromInt(0), .formals = &.{ flag, output } },
        .{ .function = second, .body = @enumFromInt(2), .formals = &.{ output, flag } },
    }, &mapped, &context, .{});
    try std.testing.expectEqualDeep(results[0], mapped[0]);
    const forwarded = try mapped[1].instantiate(&.{ @enumFromInt(1), @enumFromInt(0) }, &.{ @enumFromInt(0), @enumFromInt(1) }, &context);
    try std.testing.expectEqualDeep(results[1], forwarded);

    // Removing the base case leaves a cycle with no normal return.
    // This is bottom, even though the frame itself is nonempty.
    semantic.node_refs.items[0] = @enumFromInt(7);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var diverging: [2]ResolvedCall = undefined;
    try inferSummaryGroup(&semantic, &.{}, &.{
        .{ .function = first, .body = @enumFromInt(0), .formals = &.{ flag, output } },
        .{ .function = second, .body = @enumFromInt(2), .formals = &.{ output, flag } },
    }, &diverging, &context, arena.allocator(), .{});
    for (diverging) |summary| try std.testing.expect(summary.effect.isBottom());
}

test "safety graph choice assignments correlate canonical results with state changes" {
    const a = std.testing.allocator;
    var semantic: graph.GlobalSemanticGraph = .{};
    defer semantic.deinit(a);
    const source: @FieldType(graph.Node, "source") = .{ .file_index = 0, .offset = 0 };
    const flag: graph.GlobalBindingId = @enumFromInt(0);
    const result: graph.GlobalBindingId = @enumFromInt(1);
    const resident: graph.GlobalBindingId = @enumFromInt(2);
    const saved: graph.GlobalBindingId = @enumFromInt(3);
    const bool_type: graph.GlobalTypeId = @enumFromInt(0);
    const choice: graph.GlobalTypeId = @enumFromInt(1);
    const name: graph.StringRange = .{ .start = 0, .len = 0 };
    try semantic.types.appendSlice(a, &.{
        .{ .builtin = .Bool },
        .{ .structural_choice = .{ .variants = .{ .start = 0, .len = 2 } } },
    });
    try semantic.variants.appendSlice(a, &.{
        .{ .name = name, .source = source, .value = 10 },
        .{ .name = name, .source = source, .value = 42 },
    });
    for ([_]graph.GlobalTypeId{ bool_type, choice, bool_type, choice }) |ty| {
        try semantic.bindings.append(a, .{ .name = name, .source = source, .ty = ty, .mutability = .variable });
    }
    try semantic.nodes.appendSlice(a, &.{
        .{ .source = source, .ty = bool_type, .content = .{ .binding_use = flag } },
        .{ .source = source, .ty = choice, .content = .{ .choice_literal = .{ .choice_type = choice, .variant = @enumFromInt(0), .payload = null } } },
        .{ .source = source, .ty = choice, .content = .{ .choice_literal = .{ .choice_type = choice, .variant = @enumFromInt(1), .payload = null } } },
        .{ .source = source, .ty = null, .content = .{ .assignment = .{ .binding = result, .value = @enumFromInt(1) } } },
        .{ .source = source, .ty = null, .content = .{ .assignment = .{ .binding = result, .value = @enumFromInt(2) } } },
        .{ .source = source, .ty = null, .content = .{ .if_statement = .{ .condition = @enumFromInt(0), .then_block = @enumFromInt(1), .else_block = @enumFromInt(2) } } },
        .{ .source = source, .ty = choice, .content = .{ .binding_use = result } },
        .{ .source = source, .ty = bool_type, .content = .{ .bool_literal = true } },
        .{ .source = source, .ty = null, .content = .{ .assignment = .{ .binding = resident, .value = @enumFromInt(7) } } },
        .{ .source = source, .ty = null, .content = .{ .if_statement = .{
            .condition = @enumFromInt(12),
            .then_block = @enumFromInt(3),
            .else_block = null,
            .choice_test = .{ .choice_value = @enumFromInt(12), .choice_type = choice, .variant = @enumFromInt(1), .then_has_variant = true },
        } } },
        .{ .source = source, .ty = null, .content = .{ .assignment = .{ .binding = saved, .value = @enumFromInt(6) } } },
        .{ .source = source, .ty = null, .content = .{ .assignment = .{ .binding = result, .value = @enumFromInt(1) } } },
        .{ .source = source, .ty = choice, .content = .{ .binding_use = saved } },
    });
    for ([_]u32{ 5, 10, 11, 9, 4, 3, 8 }) |id| try semantic.node_refs.append(a, @enumFromInt(id));
    try semantic.blocks.appendSlice(a, &.{
        .{ .nodes = .{ .start = 0, .len = 4 } },
        .{ .nodes = .{ .start = 4, .len = 1 } },
        .{ .nodes = .{ .start = 5, .len = 1 } },
        .{ .nodes = .{ .start = 6, .len = 1 } },
    });
    var context: decision.Context = .{ .allocator = a };
    defer context.deinit();
    const body = (try infer(&semantic, @enumFromInt(0), &.{ flag, result, resident, saved }, &context, .{})).?;
    const Valuation = struct {
        entry: u4,
        exit: u4,
        pub fn read(self: @This(), slot: Slot) bool {
            const coordinate = decision.Relation.decodeCoordinate(slot);
            const bits = if (coordinate.phase == .input) self.entry else self.exit;
            return bits & (@as(u4, 1) << @as(u2, @intCast(@intFromEnum(coordinate.slot)))) != 0;
        }
    };
    try std.testing.expectEqual(.no, body.violates);
    for (0..16) |raw_entry| {
        const entry: u4 = @intCast(raw_entry);
        const expected = if (entry & 1 != 0) @as(u4, 13) else entry & 4;
        for (0..16) |exit| {
            try std.testing.expectEqual(expected == exit, context.evaluate(body.returns, Valuation{ .entry = entry, .exit = @intCast(exit) }));
        }
    }

    // Matching a saved tag selects the same effects as testing it.
    try semantic.switch_cases.append(a, .{
        .value = @enumFromInt(2),
        .variant = @enumFromInt(1),
        .body = @enumFromInt(3),
        .payload_binding = null,
    });
    try semantic.switches.append(a, .{
        .expression = @enumFromInt(12),
        .cases = .{ .start = 0, .len = 1 },
        .default_block = null,
        .exhaustive = false,
    });
    semantic.nodes.items[9].content = .{ .switch_statement = @enumFromInt(0) };
    const matched = (try infer(&semantic, @enumFromInt(0), &.{ flag, result, resident, saved }, &context, .{})).?;
    try std.testing.expectEqualDeep(body, matched);

    // Replace the local choice construction with a call exposing the
    // same correlation in its own two-coordinate frame.
    const callee: graph.GlobalFunctionId = @enumFromInt(0);
    try semantic.nodes.appendSlice(a, &.{
        .{ .source = source, .ty = null, .content = .{ .address_of = @enumFromInt(0) } },
        .{ .source = source, .ty = null, .content = .{ .struct_value_literal = .{ .fields = .{ .start = 0, .len = 1 } } } },
        .{ .source = source, .ty = choice, .content = .{ .function_call = .{ .callee = callee, .input = @enumFromInt(14) } } },
        .{ .source = source, .ty = null, .content = .{ .assignment = .{ .binding = result, .value = @enumFromInt(15) } } },
    });
    try semantic.value_fields.append(a, .{ .name = name, .value = @enumFromInt(13) });
    semantic.node_refs.items[0] = @enumFromInt(16);
    const formal_scope: []const Slot = &.{ @enumFromInt(0), @enumFromInt(1) };
    const flag_value = try context.variable(formal_scope[0]);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const product = try Product.fromTransformer(.{ .writes = &.{
        .{ .slot = formal_scope[1], .value = flag_value },
    } }, &context, arena.allocator());
    var call: ResolvedCall = .{ .callee = callee, .effect = product, .formal_count = 1, .result_type = choice };
    const called = (try inferWithCalls(&semantic, @enumFromInt(0), &.{ flag, result, resident, saved }, &.{call}, &context, .{})).?;
    try std.testing.expectEqualDeep(body, called);

    const address_argument = semantic.nodes.items[13];
    semantic.nodes.items[13].content = .{ .bool_literal = true };
    semantic.nodes.items[13].ty = bool_type;
    try std.testing.expectError(error.MissingCoordinate, inferWithCalls(
        &semantic,
        @enumFromInt(0),
        &.{ flag, result, resident, saved },
        &.{call},
        &context,
        .{},
    ));
    var constant_call = call;
    constant_call.copied_bit_arguments = &.{0};
    var guarded_literal = product;
    guarded_literal.violates = try context.variable(decision.Relation.coordinate(formal_scope[0], .input));
    constant_call.effect = guarded_literal;
    const true_actual = (try inferWithCalls(&semantic, @enumFromInt(0), &.{ flag, result, resident, saved }, &.{constant_call}, &context, .{})).?;
    try std.testing.expectEqual(.yes, true_actual.violates);
    semantic.nodes.items[13].content = .{ .bool_literal = false };
    const false_actual = (try inferWithCalls(&semantic, @enumFromInt(0), &.{ flag, result, resident, saved }, &.{constant_call}, &context, .{})).?;
    try std.testing.expectEqual(.no, false_actual.violates);
    semantic.nodes.items[13] = address_argument;

    // The caller snapshots the returned tag before replacing its slot.
    // Filtering on that snapshot must retain the frame of the skipped write.
    const caller_scope: []const Slot = &.{ @enumFromInt(0), @enumFromInt(1), @enumFromInt(2), @enumFromInt(3) };
    const caller_effect = try Product.fromRelation(called, caller_scope, &context, arena.allocator());
    const saved_tag = try context.variable(decision.Relation.coordinate(caller_scope[3], .input));
    const skipped_write = try caller_effect.selectOutcome(try context.select(saved_tag, .no, .yes), &context, arena.allocator());
    try std.testing.expect(try skipped_write.preservesCell(caller_scope[2], &context));
    const taken_write = try caller_effect.selectOutcome(saved_tag, &context, arena.allocator());
    try std.testing.expect(!try taken_write.preservesCell(caller_scope[2], &context));
    const selected_exits = try skipped_write.join(taken_write, &context, arena.allocator());
    try std.testing.expectEqualDeep(called, try selected_exits.materialize(caller_scope, &context, arena.allocator()));

    // Discharge a callee-local contract, then transport its admission
    // and correlated return through an ordinary call in the caller.
    const admission = try context.variable(decision.Relation.coordinate(formal_scope[0], .input));
    try std.testing.expectEqual(null, try product.checkContract(admission, product, &context));
    call.effect = try product.publishContract(admission, product, &context, arena.allocator());
    const contracted = (try inferWithCalls(&semantic, @enumFromInt(0), &.{ flag, result, resident, saved }, &.{call}, &context, .{})).?;
    try std.testing.expectEqual(admission, try contracted.returnDomain(&context));
    try std.testing.expectEqual(try context.select(admission, .no, .yes), contracted.violates);
    try std.testing.expectEqual(try context.select(admission, called.returns, .no), contracted.returns);
    const contracted_caller = try Product.fromRelation(contracted, caller_scope, &context, arena.allocator());
    const impossible_return = try contracted_caller.selectOutcome(try context.select(saved_tag, .no, .yes), &context, arena.allocator());
    try std.testing.expectEqual(.no, try impossible_return.returnDomain(&context));
    try std.testing.expectEqual(contracted.violates, impossible_return.violates);

    // The result coordinate follows temporal inputs, and the caller's
    // saved tag keeps the effect correlated with the same backing snapshot.
    const formal_backing: Slot = @enumFromInt(1);
    const formal_result: Slot = @enumFromInt(2);
    const pointer_type: graph.GlobalTypeId = @enumFromInt(semantic.types.items.len);
    try semantic.types.append(a, .{ .pointer = .{ .child = bool_type, .mutability = .read_write } });
    const pointer: graph.GlobalBindingId = @enumFromInt(semantic.bindings.items.len);
    try semantic.bindings.append(a, .{ .name = name, .source = source, .ty = pointer_type, .mutability = .constant });
    const original_argument = semantic.nodes.items[13];
    semantic.nodes.items[13].content = .{ .binding_use = pointer };
    semantic.nodes.items[13].ty = pointer_type;
    const caller_backing: Slot = @enumFromInt(5);
    const formal_live = try context.variable(formal_backing);
    var observing_call = call;
    observing_call.observations = &.{.{ .argument = 0 }};
    observing_call.effect = try Product.fromTransformer(.{
        .returns = formal_live,
        .violates = try context.select(formal_live, .no, .yes),
        .writes = &.{.{ .slot = formal_result, .value = flag_value }},
    }, &context, arena.allocator());
    const observed = (try inferWithEvidence(
        &semantic,
        @enumFromInt(0),
        &.{ flag, result, resident, saved, pointer },
        &.{observing_call},
        .{
            .extra_slots = 1,
            .exact_referents = &.{pointer},
            .observed_backings = &.{.{ .binding = pointer, .live = caller_backing }},
        },
        &context,
        .{},
    )).?;
    semantic.nodes.items[13] = original_argument;
    const caller_live = try context.variable(decision.Relation.coordinate(caller_backing, .input));
    try std.testing.expectEqual(caller_live, try observed.returnDomain(&context));
    try std.testing.expectEqual(try context.select(caller_live, .no, .yes), observed.violates);
    const pointee = try context.variable(decision.Relation.coordinate(@enumFromInt(4), .input));
    const returned_tag = try context.variable(decision.Relation.coordinate(caller_scope[3], .output));
    const wrong_tag = try context.select(pointee, try context.select(returned_tag, .no, .yes), returned_tag);
    try std.testing.expectEqual(.no, try context.select(wrong_tag, observed.returns, .no));

    const write_permission: Slot = @enumFromInt(4);
    call.effect = product;
    const guarded_call = (try inferWithEvidence(
        &semantic,
        @enumFromInt(0),
        &.{ flag, result, resident, saved },
        &.{call},
        .{ .extra_slots = 1, .authority = &.{.{ .binding = flag, .write = write_permission }} },
        &context,
        .{},
    )).?;
    const write_entry = try context.variable(decision.Relation.coordinate(write_permission, .input));
    try std.testing.expectEqual(try context.select(write_entry, .no, .yes), guarded_call.violates);
    try std.testing.expectEqual(write_entry, try guarded_call.returnDomain(&context));
    call.effect = try Product.fromTransformer(.{
        .returns = try context.variable(formal_scope[1]),
    }, &context, arena.allocator());
    try std.testing.expectError(error.UnsupportedTransformerNode, inferWithCalls(
        &semantic,
        @enumFromInt(0),
        &.{ flag, result, resident, saved },
        &.{call},
        &context,
        .{},
    ));

    // The worklist must discover the call in an assignment and revisit
    // the caller when the callee's result relation becomes available.
    const callee_body: graph.GlobalBlockId = @enumFromInt(semantic.blocks.items.len);
    const callee_start: u32 = @intCast(semantic.node_refs.items.len);
    try semantic.node_refs.append(a, @enumFromInt(5));
    try semantic.blocks.append(a, .{ .nodes = .{ .start = callee_start, .len = 1 } });
    const return_node: graph.GlobalNodeId = @enumFromInt(semantic.nodes.items.len);
    try semantic.nodes.append(a, .{ .source = source, .ty = null, .content = .{ .return_statement = .{
        .expression = null,
        .cleanup = .{ .start = 0, .len = 0 },
    } } });
    const early_start: u32 = @intCast(semantic.node_refs.items.len);
    try semantic.node_refs.appendSlice(a, &.{ @enumFromInt(3), return_node });
    semantic.blocks.items[2].nodes = .{ .start = early_start, .len = 2 };
    semantic.blocks.items[1].ret_val = @enumFromInt(4);
    var inferred: [2]decision.Relation = undefined;
    try inferGroup(&semantic, &.{}, &.{
        .{ .function = @enumFromInt(1), .body = @enumFromInt(0), .formals = &.{ flag, result, resident, saved } },
        .{ .function = callee, .body = callee_body, .formals = &.{ flag, result }, .result = result },
    }, &inferred, &context, .{});
    try std.testing.expectEqualDeep(try product.materialize(formal_scope, &context, arena.allocator()), inferred[1]);
    try std.testing.expectEqualDeep(body, inferred[0]);
}

test "safety graph moves consume custody through the decision relation" {
    const a = std.testing.allocator;
    var semantic: graph.GlobalSemanticGraph = .{};
    defer semantic.deinit(a);
    const location: @FieldType(graph.Node, "source") = .{ .file_index = 0, .offset = 0 };
    const owner_type: graph.GlobalTypeId = @enumFromInt(0);
    const source: graph.GlobalBindingId = @enumFromInt(0);
    const target: graph.GlobalBindingId = @enumFromInt(1);
    const permission: Slot = @enumFromInt(2);
    try semantic.types.append(a, .{ .structural = .{ .fields = .{ .start = 0, .len = 0 } } });
    for (0..2) |_| try semantic.bindings.append(a, .{
        .name = .{ .start = 0, .len = 0 },
        .source = location,
        .ty = owner_type,
        .mutability = .variable,
    });
    try semantic.nodes.appendSlice(a, &.{
        .{ .source = location, .ty = owner_type, .content = .{ .binding_use = source } },
        .{ .source = location, .ty = owner_type, .content = .{ .move_value = @enumFromInt(0) } },
        .{ .source = location, .ty = null, .content = .{ .assignment = .{ .binding = target, .value = @enumFromInt(1) } } },
    });
    try semantic.node_refs.appendSlice(a, &.{ @enumFromInt(2), @enumFromInt(2) });
    try semantic.blocks.append(a, .{ .nodes = .{ .start = 0, .len = 1 } });
    var context: decision.Context = .{ .allocator = a };
    defer context.deinit();
    const evidence: Evidence = .{
        .extra_slots = 1,
        .custody = &.{ source, target },
        .authority = &.{.{ .binding = source, .write = permission }},
    };
    const footprint: []const Slot = &.{ @enumFromInt(0), @enumFromInt(1), permission };
    const expected = try decision.Relation.moveCustody(footprint[0], footprint[1], try context.variable(permission), footprint, &context);
    const actual = (try inferWithEvidence(&semantic, @enumFromInt(0), &.{ source, target }, &.{}, evidence, &context, .{})).?;
    try std.testing.expectEqualDeep(expected, actual);
    {
        var observed = evidence;
        observed.extra_slots = 2;
        const saved: Slot = @enumFromInt(3);
        observed.value_observations = &.{.{ .storage = footprint[0], .live = saved }};
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const observed_move = (try inferProduct(&semantic, @enumFromInt(0), &.{ source, target }, &.{}, observed, &context, arena.allocator(), .{})).?.effect;
        const live = try context.variable(decision.Relation.coordinate(saved, .input));
        const ready = try expected.returnDomain(&context);
        try std.testing.expectEqual(ready, try observed_move.returnDomain(&context));
        try std.testing.expect(try observed_move.establishes(try context.select(live, ready, .no), try context.select(live, .no, .yes), &context));
    }
    var consumes_source = evidence;
    consumes_source.consumed_formals = &.{source};
    semantic.blocks.items[0].nodes.len = 0;
    const unconsumed = (try inferWithEvidence(&semantic, @enumFromInt(0), &.{ source, target }, &.{}, consumes_source, &context, .{})).?;
    const source_occupied = try context.variable(decision.Relation.coordinate(footprint[0], .input));
    try std.testing.expectEqual(source_occupied, unconsumed.violates);
    semantic.blocks.items[0].nodes.len = 1;
    const consumed = (try inferWithEvidence(&semantic, @enumFromInt(0), &.{ source, target }, &.{}, consumes_source, &context, .{})).?;
    try std.testing.expectEqualDeep(expected, consumed);

    const source_origin: Slot = @enumFromInt(3);
    const target_origin: Slot = @enumFromInt(4);
    var provenance = evidence;
    provenance.extra_slots = 3;
    provenance.custody_origins = &.{
        .{ .binding = source, .classes = &.{source_origin} },
        .{ .binding = target, .classes = &.{target_origin} },
    };
    const tracked = (try inferWithEvidence(&semantic, @enumFromInt(0), &.{ source, target }, &.{}, provenance, &context, .{})).?;
    const before = try context.variable(decision.Relation.coordinate(source_origin, .input));
    const after = try context.variable(decision.Relation.coordinate(target_origin, .output));
    const differs = try context.select(before, try context.select(after, .no, .yes), after);
    try std.testing.expectEqual(.no, try context.select(differs, tracked.returns, .no));
    const target_origin_at_entry = try context.variable(decision.Relation.coordinate(target_origin, .input));
    const permitted = try context.select(target_origin_at_entry, .no, try expected.returnDomain(&context));
    try std.testing.expectEqual(permitted, try tracked.returnDomain(&context));
    semantic.blocks.items[0].nodes.len = 2;
    const twice = (try inferWithEvidence(&semantic, @enumFromInt(0), &.{ source, target }, &.{}, evidence, &context, .{})).?;
    try std.testing.expectEqual(.no, twice.returns);
    try std.testing.expectEqual(.yes, twice.violates);

    const reference_type: graph.GlobalTypeId = @enumFromInt(1);
    try semantic.types.append(a, .{ .pointer = .{ .child = owner_type, .mutability = .read_write } });
    try semantic.nodes.appendSlice(a, &.{
        .{ .source = location, .ty = owner_type, .content = .{ .binding_use = target } },
        .{ .source = location, .ty = reference_type, .content = .{ .address_of = @enumFromInt(3) } },
        .{ .source = location, .ty = reference_type, .content = .{ .address_of = @enumFromInt(0) } },
        .{ .source = location, .ty = owner_type, .content = .{ .dereference = .{
            .pointer = @enumFromInt(5),
            .ty = owner_type,
            .pointer_type = reference_type,
        } } },
        .{ .source = location, .ty = owner_type, .content = .{ .move_value = @enumFromInt(6) } },
        .{ .source = location, .ty = null, .content = .{ .pointer_assignment = .{
            .pointer = @enumFromInt(4),
            .value = @enumFromInt(7),
        } } },
    });
    semantic.node_refs.items[0] = @enumFromInt(8);
    semantic.blocks.items[0].nodes.len = 1;
    const indirect = (try inferWithEvidence(&semantic, @enumFromInt(0), &.{ source, target }, &.{}, evidence, &context, .{})).?;
    try std.testing.expectEqualDeep(expected, indirect);
    semantic.nodes.items[8].content.pointer_assignment.pointer = @enumFromInt(5);
    try std.testing.expectError(error.UnprovedSeparation, inferWithEvidence(
        &semantic,
        @enumFromInt(0),
        &.{ source, target },
        &.{},
        evidence,
        &context,
        .{},
    ));

    // Move out and back using fresh addresses. A saved reference to
    // the source still observes the generation that the first move ended.
    const saved: graph.GlobalBindingId = @enumFromInt(2);
    try semantic.bindings.append(a, .{
        .name = .{ .start = 0, .len = 0 },
        .source = location,
        .ty = reference_type,
        .mutability = .constant,
        .initialization = @enumFromInt(5),
    });
    try semantic.nodes.appendSlice(a, &.{
        .{ .source = location, .ty = owner_type, .content = .{ .move_value = @enumFromInt(3) } },
        .{ .source = location, .ty = null, .content = .{ .assignment = .{ .binding = source, .value = @enumFromInt(9) } } },
        .{ .source = location, .ty = reference_type, .content = .{ .binding_use = saved } },
    });
    semantic.nodes.items[6].content.dereference.pointer = @enumFromInt(11);
    semantic.nodes.items[8].content.pointer_assignment.pointer = @enumFromInt(4);
    const declare_saved: graph.GlobalNodeId = @enumFromInt(semantic.nodes.items.len);
    try semantic.nodes.append(a, .{ .source = location, .ty = null, .content = .{ .binding_declaration = saved } });
    try semantic.node_refs.insert(a, 0, declare_saved);
    semantic.blocks.items[0].nodes.len = 2;
    const bindings = &.{ source, target };
    const both: Evidence = .{ .custody = bindings };
    const through_saved = (try inferWithEvidence(&semantic, @enumFromInt(0), bindings, &.{}, both, &context, .{})).?;
    const owned = try context.variable(decision.Relation.coordinate(@enumFromInt(0), .input));
    const vacant = try context.select(try context.variable(decision.Relation.coordinate(@enumFromInt(1), .input)), .no, .yes);
    const ready = try context.select(owned, vacant, .no);
    try std.testing.expectEqual(ready, try through_saved.returnDomain(&context));

    try semantic.node_refs.append(a, @enumFromInt(8));
    semantic.node_refs.items[1] = @enumFromInt(2);
    semantic.node_refs.items[2] = @enumFromInt(10);
    semantic.blocks.items[0].nodes.len = 4;
    const stale = (try inferWithEvidence(&semantic, @enumFromInt(0), bindings, &.{}, both, &context, .{})).?;
    try std.testing.expectEqual(.no, stale.returns);
    try std.testing.expectEqual(.yes, stale.violates);

    // A fresh observation and a stale snapshot coexist at the same
    // address. Renewing one must leave the other unusable.
    const fresh: graph.GlobalBindingId = @enumFromInt(3);
    try semantic.bindings.append(a, .{
        .name = .{ .start = 0, .len = 0 },
        .source = location,
        .ty = reference_type,
        .mutability = .constant,
        .initialization = @enumFromInt(5),
    });
    const declare: graph.GlobalNodeId = @enumFromInt(semantic.nodes.items.len);
    try semantic.nodes.append(a, .{ .source = location, .ty = null, .content = .{ .binding_declaration = fresh } });
    const fresh_use: graph.GlobalNodeId = @enumFromInt(semantic.nodes.items.len);
    try semantic.nodes.append(a, .{ .source = location, .ty = reference_type, .content = .{ .binding_use = fresh } });
    semantic.node_refs.items[3] = declare;
    var inspect = both;
    inspect.retain_local_observations = true;
    const rebound = (try inferWithEvidence(&semantic, @enumFromInt(0), bindings, &.{}, inspect, &context, .{})).?;
    const old_live = try context.variable(decision.Relation.coordinate(@enumFromInt(2), .output));
    const new_live = try context.variable(decision.Relation.coordinate(@enumFromInt(3), .output));
    try std.testing.expectEqual(.no, try context.select(old_live, rebound.returns, .no));
    try std.testing.expectEqual(.no, try context.select(new_live, rebound.returns, .no));

    const published = (try inferWithEvidence(&semantic, @enumFromInt(0), bindings, &.{}, both, &context, .{})).?;
    const published_cells: []const Slot = &.{ @enumFromInt(0), @enumFromInt(1) };
    try std.testing.expectEqualDeep(published, try published.instantiate(published_cells, published_cells, &context));

    try semantic.node_refs.append(a, @enumFromInt(8));
    semantic.blocks.items[0].nodes.len = 5;
    const old_after_reborrow = (try inferWithEvidence(&semantic, @enumFromInt(0), bindings, &.{}, both, &context, .{})).?;
    try std.testing.expectEqual(.no, old_after_reborrow.returns);
    try std.testing.expectEqual(.yes, old_after_reborrow.violates);

    semantic.nodes.items[6].content.dereference.pointer = fresh_use;
    const refreshed = (try inferWithEvidence(&semantic, @enumFromInt(0), bindings, &.{}, both, &context, .{})).?;
    const owned_and_vacant = try context.select(owned, vacant, .no);
    try std.testing.expectEqual(owned_and_vacant, try refreshed.returnDomain(&context));
    try std.testing.expect(!try refreshed.readsEntry(@enumFromInt(3), &context, a));
    try std.testing.expect(!try refreshed.readsEntry(@enumFromInt(2), &context, a));

    // Copying a saved handle after a move out and back cannot renew it.
    semantic.bindings.items[@intFromEnum(fresh)].initialization = @enumFromInt(11);
    const copied_stale = (try inferWithEvidence(&semantic, @enumFromInt(0), bindings, &.{}, both, &context, .{})).?;
    try std.testing.expectEqual(.no, copied_stale.returns);
    try std.testing.expectEqual(.yes, copied_stale.violates);

    // Copying before any move reflects the source's entry observation.
    semantic.node_refs.items[1] = declare;
    semantic.node_refs.items[2] = @enumFromInt(8);
    semantic.blocks.items[0].nodes.len = 3;
    const copied_live = (try inferWithEvidence(&semantic, @enumFromInt(0), bindings, &.{}, both, &context, .{})).?;
    try std.testing.expectEqual(ready, try copied_live.returnDomain(&context));
    semantic.node_refs.items[1] = @enumFromInt(2);
    semantic.node_refs.items[2] = @enumFromInt(10);
    semantic.blocks.items[0].nodes.len = 5;
    semantic.bindings.items[@intFromEnum(fresh)].initialization = @enumFromInt(5);

    // Observing the same resident resource through a read-only handle
    // needs live custody but grants no authority to move the owner.
    const read_only: graph.GlobalTypeId = @enumFromInt(semantic.types.items.len);
    try semantic.types.append(a, .{ .pointer = .{ .child = owner_type, .mutability = .read_only } });
    semantic.bindings.items[@intFromEnum(fresh)].ty = read_only;
    semantic.nodes.items[@intFromEnum(fresh_use)].ty = read_only;
    try std.testing.expectError(error.UnsupportedTransformerNode, inferWithEvidence(
        &semantic,
        @enumFromInt(0),
        bindings,
        &.{},
        both,
        &context,
        .{},
    ));
    semantic.blocks.items[0].nodes.len = 4;
    const ro_input: graph.GlobalNodeId = @enumFromInt(semantic.nodes.items.len);
    const ro_call: graph.GlobalNodeId = @enumFromInt(@intFromEnum(ro_input) + 1);
    const ro_result: graph.GlobalNodeId = @enumFromInt(@intFromEnum(ro_input) + 2);
    const ro_function: graph.GlobalFunctionId = @enumFromInt(semantic.functions.items.len);
    const ro_field: u32 = @intCast(semantic.value_fields.items.len);
    try semantic.value_fields.append(a, .{ .name = .{ .start = 0, .len = 0 }, .value = @enumFromInt(5) });
    try semantic.functions.append(a, .{
        .declaration = @enumFromInt(0),
        .input = .{ .start = 0, .len = 1 },
        .output = .{ .start = 0, .len = 1 },
        .safety_primitive = .read_reference,
    });
    try semantic.nodes.appendSlice(a, &.{
        .{ .source = location, .ty = null, .content = .{ .struct_value_literal = .{ .fields = .{ .start = ro_field, .len = 1 } } } },
        .{ .source = location, .ty = null, .content = .{ .function_call = .{ .callee = ro_function, .input = ro_input } } },
        .{ .source = location, .ty = read_only, .content = .{ .struct_field_access = .{ .value = ro_call, .field_index = 0, .field_name = .{ .start = 0, .len = 0 } } } },
    });
    semantic.bindings.items[@intFromEnum(fresh)].initialization = ro_result;
    const observed_read_only = (try inferWithEvidence(&semantic, @enumFromInt(0), bindings, &.{}, inspect, &context, .{})).?;
    try std.testing.expectEqualDeep(rebound, observed_read_only);

    semantic.value_fields.items[ro_field].value = @enumFromInt(11);
    const copied_read_only = (try inferWithEvidence(&semantic, @enumFromInt(0), bindings, &.{}, both, &context, .{})).?;
    try std.testing.expectEqual(.no, copied_read_only.returns);
    try std.testing.expectEqual(.yes, copied_read_only.violates);

    _ = semantic.functions.pop();
    _ = semantic.value_fields.pop();
    semantic.bindings.items[@intFromEnum(fresh)].initialization = @enumFromInt(5);
    semantic.bindings.items[@intFromEnum(fresh)].ty = reference_type;
    semantic.nodes.items[@intFromEnum(fresh_use)].ty = reference_type;
    semantic.blocks.items[0].nodes.len = 5;

    const inner: graph.GlobalBlockId = @enumFromInt(semantic.blocks.items.len);
    const inner_start: u32 = @intCast(semantic.node_refs.items.len);
    try semantic.node_refs.append(a, declare);
    try semantic.blocks.append(a, .{ .nodes = .{ .start = inner_start, .len = 1 } });
    const nested: graph.GlobalNodeId = @enumFromInt(semantic.nodes.items.len);
    try semantic.nodes.append(a, .{ .source = location, .ty = null, .content = .{ .code_block = inner } });
    semantic.node_refs.items[3] = nested;
    const after_scope = (try inferWithEvidence(&semantic, @enumFromInt(0), bindings, &.{}, both, &context, .{})).?;
    try std.testing.expectEqual(.no, after_scope.returns);
    try std.testing.expectEqual(.yes, after_scope.violates);

    _ = semantic.node_refs.orderedRemove(0);

    const input_id: graph.GlobalNodeId = @enumFromInt(semantic.nodes.items.len);
    try semantic.nodes.append(a, .{ .source = location, .ty = null, .content = .{ .struct_value_literal = .{
        .fields = .{ .start = 0, .len = 2 },
    } } });
    try semantic.value_fields.appendSlice(a, &.{
        .{ .name = .{ .start = 0, .len = 0 }, .value = @enumFromInt(4) },
        .{ .name = .{ .start = 0, .len = 0 }, .value = @enumFromInt(1) },
    });
    try semantic.functions.append(a, .{
        .declaration = @enumFromInt(0),
        .input = .{ .start = 0, .len = 2 },
        .output = .{ .start = 0, .len = 0 },
        .safety_primitive = .trusted_opaque_move,
    });
    const primitive_call: graph.GlobalNodeId = @enumFromInt(semantic.nodes.items.len);
    try semantic.nodes.append(a, .{ .source = location, .ty = null, .content = .{ .function_call = .{
        .callee = @enumFromInt(0),
        .input = input_id,
    } } });
    semantic.node_refs.items[0] = primitive_call;
    semantic.blocks.items[0].nodes.len = 1;
    const opaque_move = (try inferWithEvidence(&semantic, @enumFromInt(0), &.{ source, target }, &.{}, evidence, &context, .{})).?;
    try std.testing.expectEqualDeep(expected, opaque_move);
    semantic.functions.items[0].safety_primitive = .none;
    try std.testing.expectError(error.MissingCallTransformer, inferWithEvidence(
        &semantic,
        @enumFromInt(0),
        &.{ source, target },
        &.{},
        evidence,
        &context,
        .{},
    ));

    semantic.functions.items[0].safety_primitive = .trusted_opaque_move_in;
    semantic.functions.items[0].input.len = 3;
    const anchor_use: graph.GlobalNodeId = @enumFromInt(semantic.nodes.items.len);
    try semantic.nodes.append(a, .{ .source = location, .ty = reference_type, .content = .{ .binding_use = saved } });
    try semantic.value_fields.insert(a, 0, .{ .name = .{ .start = 0, .len = 0 }, .value = anchor_use });
    semantic.nodes.items[@intFromEnum(input_id)].content.struct_value_literal.fields.len = 3;
    const dependent: Evidence = .{
        .extra_slots = 4,
        .custody = &.{ source, target },
        .opaque_retention = &.{.{
            .anchor = saved,
            .source = source,
            .destination = target,
            .dependencies = &.{
                .{ .value = @enumFromInt(2), .domain = @enumFromInt(3) },
                .{ .value = @enumFromInt(4), .domain = @enumFromInt(5) },
                .{ .value = @enumFromInt(4), .domain = @enumFromInt(3) },
            },
        }},
    };
    const domain_cells: []const Slot = &.{
        @enumFromInt(0), @enumFromInt(1), @enumFromInt(2), @enumFromInt(3), @enumFromInt(4), @enumFromInt(5),
    };
    const transfer = try decision.Relation.moveCustody(domain_cells[0], domain_cells[1], .yes, domain_cells, &context);
    const retain = try decision.Relation.retainDependencies(&.{.{ .value = domain_cells[2], .domain = domain_cells[3] }}, domain_cells, &context);
    const through_domain = (try inferWithEvidence(&semantic, @enumFromInt(0), &.{ source, target }, &.{}, dependent, &context, .{})).?;
    const second = try decision.Relation.retainDependencies(&.{.{ .value = domain_cells[4], .domain = domain_cells[5] }}, domain_cells, &context);
    const shared = try decision.Relation.retainDependencies(&.{.{ .value = domain_cells[4], .domain = domain_cells[3] }}, domain_cells, &context);
    const serial = try (try (try transfer.then(shared, &context)).then(second, &context)).then(retain, &context);
    try std.testing.expectEqualDeep(serial, through_domain);
    var published_arena = std.heap.ArenaAllocator.init(a);
    defer published_arena.deinit();
    const modular = (try inferProduct(&semantic, @enumFromInt(0), &.{ source, target }, &.{}, dependent, &context, published_arena.allocator(), .{})).?;
    var overlapping_evidence = dependent;
    overlapping_evidence.value_observations = &.{
        .{ .storage = @enumFromInt(0), .live = @enumFromInt(3) },
    };
    try std.testing.expectError(error.InvalidEvidenceCoordinate, inferProduct(
        &semantic,
        @enumFromInt(0),
        &.{ source, target },
        &.{},
        overlapping_evidence,
        &context,
        published_arena.allocator(),
        .{},
    ));
    var overlapping_retention = dependent.opaque_retention[0];
    overlapping_retention.dependencies = &.{
        .{ .value = domain_cells[2], .domain = domain_cells[3] },
        .{ .value = domain_cells[3], .domain = domain_cells[4] },
    };
    var conflicting_roles = dependent;
    conflicting_roles.opaque_retention = &.{overlapping_retention};
    try std.testing.expectError(error.InvalidEvidenceCoordinate, inferProduct(
        &semantic,
        @enumFromInt(0),
        &.{ source, target },
        &.{},
        conflicting_roles,
        &context,
        published_arena.allocator(),
        .{},
    ));
    try std.testing.expectEqual(domain_cells.len, modular.width);
    try std.testing.expectEqual(@as(usize, 2), modular.effect.factors.items.len);
    try std.testing.expectEqualDeep(serial, try modular.effect.materialize(domain_cells, &context, published_arena.allocator()));

    // A region contract publishes a live destination and transfers
    // cleanup custody. Its admission is expressed in entry coordinates.
    const admitted = try context.select(
        try context.variable(decision.Relation.coordinate(domain_cells[0], .input)),
        try context.select(try context.variable(decision.Relation.coordinate(domain_cells[1], .input)), .no, .yes),
        .no,
    );
    const custody = try decision.Relation.fromTransformer(.{ .writes = &.{
        .{ .slot = domain_cells[0], .value = .no },
        .{ .slot = domain_cells[1], .value = .yes },
    } }, domain_cells[0..2], &context);
    const custody_post = try Product.fromRelation(custody, domain_cells[0..2], &context, published_arena.allocator());
    const dependency_post = try Product.retention(dependent.opaque_retention[0].dependencies, &context, published_arena.allocator());
    const promised = try custody_post.then(dependency_post, &context, published_arena.allocator());
    try std.testing.expectEqual(null, try modular.effect.checkContract(admitted, promised, &context));
    const checked_call = try modular.effect.publishContract(admitted, promised, &context, published_arena.allocator());
    try std.testing.expectEqualDeep(serial, try checked_call.materialize(domain_cells, &context, published_arena.allocator()));

    // Check a library representation invariant for one arbitrary
    // selected slot. The independent visibility cell abstracts whether
    // the slot is exposed by the library's own range check.
    const visible_slot: Slot = @enumFromInt(domain_cells.len);
    const visible = try context.variable(decision.Relation.coordinate(visible_slot, .input));
    const occupied = try context.variable(decision.Relation.coordinate(domain_cells[1], .input));
    const invariant = try context.select(visible, occupied, .yes);
    const begin = try context.select(visible, .no, admitted);
    const reveal = try Product.fromTransformer(.{ .writes = &.{.{ .slot = visible_slot, .value = .yes }} }, &context, published_arena.allocator());
    const insert_then_reveal = try checked_call.then(reveal, &context, published_arena.allocator());
    try std.testing.expect(try insert_then_reveal.establishes(begin, invariant, &context));
    try std.testing.expect(!try reveal.establishes(begin, invariant, &context));

    // A final invariant cannot justify an observation that was unsafe
    // before initialization.
    const observe: Product = .{ .violates = try context.select(invariant, .no, .yes) };
    const premature = try (try reveal.then(observe, &context, published_arena.allocator())).then(checked_call, &context, published_arena.allocator());
    try std.testing.expect(!try premature.establishes(begin, invariant, &context));

    try std.testing.expectEqual(
        Product.ContractFailure.stronger_requirement,
        (try modular.effect.checkContract(.yes, promised, &context)).?,
    );

    // Publishing success without executing the insertion leaves the
    // destination empty, violating the same storage contract.
    const bypass: Product = .{};
    try std.testing.expectError(error.ContractReturnsOutsideDeclaration, bypass.publishContract(admitted, promised, &context, published_arena.allocator()));
    try std.testing.expectEqual(
        Product.ContractFailure.unexpected_return,
        (try bypass.checkContract(admitted, promised, &context)).?,
    );

    // Drive the registered opaque move with a projected index.
    const byte: graph.GlobalTypeId = @enumFromInt(semantic.types.items.len);
    try semantic.types.append(a, .{ .builtin = .UInt8 });
    const queried: graph.GlobalBindingId = @enumFromInt(semantic.bindings.items.len);
    const query: graph.GlobalNodeId = @enumFromInt(semantic.nodes.items.len);
    const zero: graph.GlobalNodeId = @enumFromInt(@intFromEnum(query) + 1);
    try semantic.bindings.append(a, .{
        .name = .{ .start = 0, .len = 0 },
        .source = location,
        .ty = byte,
        .mutability = .constant,
    });
    try semantic.nodes.appendSlice(a, &.{
        .{ .source = location, .ty = byte, .content = .{ .binding_use = queried } },
        .{ .source = location, .ty = byte, .content = .{ .int_literal = 0 } },
    });
    const backing: Slot = @enumFromInt(3);
    const indexed: Evidence = .{
        .extra_slots = 3,
        .observed_backings = &.{.{ .binding = saved, .live = backing }},
        .custody = both.custody,
        .unsigned_cells = &.{.{ .binding = queried }},
        .opaque_retention = &.{.{
            .anchor = saved,
            .source = source,
            .destination = target,
            .dependencies = &.{},
            .index = .{ .queried = query, .written = zero, .other_vacant = @enumFromInt(4), .write = @enumFromInt(5) },
        }},
    };
    const indexed_move = (try inferProduct(
        &semantic,
        @enumFromInt(0),
        &.{ source, target, queried },
        &.{},
        indexed,
        &context,
        published_arena.allocator(),
        .{},
    )).?;
    var matches: decision.Formula = .yes;
    for (6..14) |bit| {
        const value = try context.variable(decision.Relation.coordinate(@enumFromInt(bit), .input));
        matches = try context.select(value, .no, matches);
    }
    const vacant_elsewhere = try context.variable(decision.Relation.coordinate(@enumFromInt(4), .input));
    const only_destination_occupied = try context.select(occupied, .no, try context.select(vacant_elsewhere, .no, .yes));
    const expected_occupancy = try context.select(matches, occupied, only_destination_occupied);
    const source_consumed = try context.select(try context.variable(decision.Relation.coordinate(@enumFromInt(0), .input)), .no, expected_occupancy);
    const backing_live = try context.variable(decision.Relation.coordinate(backing, .input));
    const writable = try context.variable(decision.Relation.coordinate(@enumFromInt(5), .input));
    const live_entry = try context.select(backing_live, try context.select(writable, admitted, .no), .no);
    const vacant_entry = try context.select(vacant_elsewhere, live_entry, .no);
    const occupied_elsewhere = try context.select(vacant_elsewhere, .no, live_entry);
    try std.testing.expect(try indexed_move.effect.establishes(try context.select(matches, occupied_elsewhere, .no), source_consumed, &context));
    try std.testing.expect(!try indexed_move.effect.establishes(try context.select(matches, .no, occupied_elsewhere), .yes, &context));
    try std.testing.expect(try indexed_move.effect.establishes(vacant_entry, source_consumed, &context));
    const no_authority = try context.select(writable, .no, try context.select(backing_live, admitted, .no));
    try std.testing.expect(!try indexed_move.effect.establishes(try context.select(matches, no_authority, .no), .yes, &context));
    try std.testing.expect(!try indexed_move.effect.establishes(try context.select(matches, .no, no_authority), .yes, &context));

    const fresh_source = try Product.fromTransformer(.{ .writes = &.{.{ .slot = @enumFromInt(0), .value = .yes }} }, &context, published_arena.allocator());
    const repeated = try (try indexed_move.effect.then(fresh_source, &context, published_arena.allocator())).then(indexed_move.effect, &context, published_arena.allocator());
    const disjoint_entry = try context.select(matches, .no, vacant_entry);
    try std.testing.expectEqual(disjoint_entry, try context.select(disjoint_entry, repeated.violates, .no));
    const retire = try Product.fromTransformer(.{ .writes = &.{.{ .slot = backing, .value = .no }} }, &context, published_arena.allocator());
    const stale_indexed_move = try retire.then(indexed_move.effect, &context, published_arena.allocator());
    try std.testing.expect(!try stale_indexed_move.establishes(live_entry, .yes, &context));
    const materialized = try stale_indexed_move.materialize(&.{}, &context, published_arena.allocator());
    try std.testing.expectEqual(.no, materialized.returns);
    try std.testing.expectEqual(.yes, materialized.violates);
    try std.testing.expect(!try indexed_move.effect.establishes(.yes, .yes, &context));

    // An insertion outside the tracked point retires an observation of
    // the abstract destination just as an insertion into a lexical slot does.
    var outside_evidence = indexed;
    outside_evidence.extra_slots += 1;
    const outside_live: Slot = @enumFromInt(6);
    outside_evidence.value_observations = &.{
        .{ .storage = @enumFromInt(4), .live = outside_live },
    };
    semantic.nodes.items[@intFromEnum(query)].content = .{ .int_literal = 1 };
    const outside_move = (try inferProduct(
        &semantic,
        @enumFromInt(0),
        &.{ source, target, queried },
        &.{},
        outside_evidence,
        &context,
        published_arena.allocator(),
        .{},
    )).?;
    const previously_live = try context.variable(decision.Relation.coordinate(outside_live, .input));
    const valid_entry = try context.select(vacant_entry, previously_live, .no);
    try std.testing.expect(try outside_move.effect.establishes(valid_entry, try context.select(previously_live, .no, .yes), &context));
    semantic.nodes.items[@intFromEnum(query)].content = .{ .binding_use = queried };

    try std.testing.expectError(error.UnrepresentedObservation, inferWithEvidence(
        &semantic,
        @enumFromInt(0),
        &.{ source, target },
        &.{},
        evidence,
        &context,
        .{},
    ));
}

test "safety graph unsigned range guards constrain all normal returns" {
    const allocator = std.testing.allocator;
    var semantic: graph.GlobalSemanticGraph = .{};
    defer semantic.deinit(allocator);
    const source: @FieldType(graph.Node, "source") = .{ .file_index = 0, .offset = 0 };
    const integer: graph.GlobalTypeId = @enumFromInt(0);
    const boolean: graph.GlobalTypeId = @enumFromInt(1);
    const index: graph.GlobalBindingId = @enumFromInt(0);
    const limit: graph.GlobalBindingId = @enumFromInt(1);
    try semantic.types.appendSlice(allocator, &.{ .{ .builtin = .UInt8 }, .{ .builtin = .Bool } });
    for (0..2) |_| try semantic.bindings.append(allocator, .{
        .name = .{ .start = 0, .len = 0 },
        .source = source,
        .ty = integer,
        .mutability = .constant,
    });
    try semantic.nodes.appendSlice(allocator, &.{
        .{ .source = source, .ty = integer, .content = .{ .binding_use = index } },
        .{ .source = source, .ty = integer, .content = .{ .binding_use = limit } },
        .{ .source = source, .ty = boolean, .content = .{ .comparison = .{
            .operator = .greater_than_or_equal,
            .left = @enumFromInt(0),
            .right = @enumFromInt(1),
        } } },
        .{ .source = source, .ty = null, .content = .abort_statement },
        .{ .source = source, .ty = null, .content = .{ .if_statement = .{
            .condition = @enumFromInt(2),
            .then_block = @enumFromInt(1),
            .else_block = null,
        } } },
    });
    try semantic.node_refs.appendSlice(allocator, &.{ @enumFromInt(4), @enumFromInt(3) });
    try semantic.blocks.appendSlice(allocator, &.{
        .{ .nodes = .{ .start = 0, .len = 1 } },
        .{ .nodes = .{ .start = 1, .len = 1 } },
    });
    var context: decision.Context = .{ .allocator = allocator };
    defer context.deinit();
    const Entry = struct {
        index: u8,
        limit: u8,

        pub fn read(self: @This(), encoded: Slot) bool {
            const coordinate = decision.Relation.decodeCoordinate(encoded);
            std.debug.assert(coordinate.phase == .input);
            const ordinal = @intFromEnum(coordinate.slot) - 2;
            const value = if (ordinal % 2 == 0) self.index else self.limit;
            return value & (@as(u8, 1) << @as(u3, @intCast(ordinal / 2))) != 0;
        }
    };
    const Operator = @FieldType(@FieldType(graph.Node.Content, "comparison"), "operator");
    var admitted: decision.Formula = .no;
    for (std.enums.values(Operator)) |operator| {
        semantic.nodes.items[2].content.comparison.operator = operator;
        const result = (try inferWithEvidence(
            &semantic,
            @enumFromInt(0),
            &.{ index, limit },
            &.{},
            .{ .unsigned_cells = &.{ .{ .binding = index }, .{ .binding = limit } } },
            &context,
            .{},
        )).?;
        try std.testing.expectEqual(.no, result.violates);
        const returns = try result.returnDomain(&context);
        if (operator == .greater_than_or_equal) admitted = returns;
        for (0..256) |i| for (0..256) |n| {
            const aborts = switch (operator) {
                .equal => i == n,
                .not_equal => i != n,
                .less_than => i < n,
                .less_than_or_equal => i <= n,
                .greater_than => i > n,
                .greater_than_or_equal => i >= n,
            };
            try std.testing.expectEqual(!aborts, context.evaluate(returns, Entry{ .index = @intCast(i), .limit = @intCast(n) }));
        };
    }
    semantic.nodes.items[2].content.comparison.operator = .greater_than_or_equal;

    semantic.bindings.items[@intFromEnum(index)].mutability = .variable;
    try semantic.nodes.appendSlice(allocator, &.{
        .{ .source = source, .ty = integer, .content = .{ .int_literal = 1 } },
        .{ .source = source, .ty = integer, .content = .{ .binary_operation = .{
            .operator = .addition,
            .left = @enumFromInt(0),
            .right = @enumFromInt(5),
        } } },
        .{ .source = source, .ty = null, .content = .{ .assignment = .{ .binding = index, .value = @enumFromInt(6) } } },
    });
    try semantic.node_refs.appendSlice(allocator, &.{ @enumFromInt(7), @enumFromInt(4) });
    semantic.blocks.items[0].nodes = .{ .start = 2, .len = 2 };
    const updated = (try inferWithEvidence(
        &semantic,
        @enumFromInt(0),
        &.{ index, limit },
        &.{},
        .{ .unsigned_cells = &.{ .{ .binding = index }, .{ .binding = limit } } },
        &context,
        .{},
    )).?;
    try std.testing.expectEqual(.no, updated.violates);
    const updated_domain = try updated.returnDomain(&context);
    for (0..256) |i| for (0..256) |n| {
        const input: Entry = .{ .index = @intCast(i), .limit = @intCast(n) };
        try std.testing.expectEqual(input.index +% 1 < input.limit, context.evaluate(updated_domain, input));
    };

    const record: graph.GlobalTypeId = @enumFromInt(2);
    const reference: graph.GlobalTypeId = @enumFromInt(3);
    try semantic.fields.append(allocator, .{ .name = .{ .start = 0, .len = 0 }, .source = source, .ty = integer });
    try semantic.types.appendSlice(allocator, &.{
        .{ .structural = .{ .fields = .{ .start = 0, .len = 1 } } },
        .{ .pointer = .{ .child = record, .mutability = .read_write } },
    });
    semantic.bindings.items[0].ty = reference;
    semantic.bindings.items[0].mutability = .constant;
    try semantic.nodes.appendSlice(allocator, &.{
        .{ .source = source, .ty = reference, .content = .{ .binding_use = index } },
        .{ .source = source, .ty = record, .content = .{ .dereference = .{
            .pointer = @enumFromInt(8),
            .ty = record,
            .pointer_type = reference,
        } } },
    });
    semantic.nodes.items[0].content = .{ .struct_field_access = .{
        .value = @enumFromInt(9),
        .field_name = .{ .start = 0, .len = 0 },
        .field_index = 0,
    } };
    semantic.nodes.items[7].content = .{ .struct_field_store = .{
        .struct_ptr = @enumFromInt(8),
        .struct_type = record,
        .field_index = 0,
        .field_type = integer,
        .value = @enumFromInt(6),
    } };
    var field_evidence: Evidence = .{
        .exact_referents = &.{index},
        .unsigned_cells = &.{ .{ .binding = index, .field = 0 }, .{ .binding = limit } },
    };
    const projected = (try inferWithEvidence(
        &semantic,
        @enumFromInt(0),
        &.{ index, limit },
        &.{},
        field_evidence,
        &context,
        .{},
    )).?;
    try std.testing.expectEqualDeep(updated, projected);
    field_evidence.exact_referents = &.{};
    try std.testing.expectError(error.InvalidEvidenceCoordinate, inferWithEvidence(
        &semantic,
        @enumFromInt(0),
        &.{ index, limit },
        &.{},
        field_evidence,
        &context,
        .{},
    ));

    field_evidence.exact_referents = &.{index};
    field_evidence.unsigned_cells = &.{.{ .binding = index, .field = 0 }};
    semantic.nodes.items[1].content = .{ .int_literal = 80 };
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const callee = (try inferProduct(
        &semantic,
        @enumFromInt(0),
        &.{index},
        &.{},
        field_evidence,
        &context,
        arena.allocator(),
        .{},
    )).?;
    const callee_fn: graph.GlobalFunctionId = @enumFromInt(0);
    const input: graph.GlobalNodeId = @enumFromInt(semantic.nodes.items.len);
    const call: graph.GlobalNodeId = @enumFromInt(@intFromEnum(input) + 1);
    try semantic.value_fields.append(allocator, .{ .name = .{ .start = 0, .len = 0 }, .value = @enumFromInt(8) });
    try semantic.nodes.appendSlice(allocator, &.{
        .{ .source = source, .ty = null, .content = .{ .struct_value_literal = .{ .fields = .{ .start = 0, .len = 1 } } } },
        .{ .source = source, .ty = null, .content = .{ .function_call = .{ .callee = callee_fn, .input = input } } },
    });
    const caller_body: graph.GlobalBlockId = @enumFromInt(semantic.blocks.items.len);
    const caller_start: u32 = @intCast(semantic.node_refs.items.len);
    try semantic.node_refs.append(allocator, call);
    try semantic.blocks.append(allocator, .{ .nodes = .{ .start = caller_start, .len = 1 } });
    const resolved: ResolvedCall = .{
        .callee = callee_fn,
        .effect = callee.effect,
        .formal_count = 1,
        .unsigned_fields = &.{.{ .argument = 0, .field = 0, .ty = integer }},
    };
    const caller = (try inferProduct(
        &semantic,
        caller_body,
        &.{index},
        &.{resolved},
        field_evidence,
        &context,
        arena.allocator(),
        .{},
    )).?;
    try std.testing.expectEqual(callee.width, caller.width);
    try std.testing.expect(try caller.effect.covers(callee.effect, &context));
    try std.testing.expect(try callee.effect.covers(caller.effect, &context));

    const reordered = (try inferProduct(
        &semantic,
        caller_body,
        &.{ limit, index },
        &.{resolved},
        field_evidence,
        &context,
        arena.allocator(),
        .{},
    )).?;
    const shifted = try callee.effect.rebase(
        &.{ @enumFromInt(1), @enumFromInt(2), @enumFromInt(3), @enumFromInt(4), @enumFromInt(5), @enumFromInt(6), @enumFromInt(7), @enumFromInt(8), @enumFromInt(9) },
        reordered.width,
        &context,
        arena.allocator(),
    );
    try std.testing.expect(try reordered.effect.covers(shifted, &context));
    try std.testing.expect(try shifted.covers(reordered.effect, &context));

    var overlapping = resolved;
    overlapping.unsigned_fields = &.{ resolved.unsigned_fields[0], resolved.unsigned_fields[0] };
    try std.testing.expectError(error.UnprovedSeparation, inferProduct(
        &semantic,
        caller_body,
        &.{index},
        &.{overlapping},
        field_evidence,
        &context,
        arena.allocator(),
        .{},
    ));

    // Capture the field before it is updated. The subsequent branch
    // reads the saved value, and the exported effect hides its cells.
    const saved: graph.GlobalBindingId = @enumFromInt(semantic.bindings.items.len);
    try semantic.bindings.append(allocator, .{
        .name = .{ .start = 0, .len = 0 },
        .source = source,
        .ty = integer,
        .mutability = .constant,
        .initialization = @enumFromInt(0),
    });
    const saved_use: graph.GlobalNodeId = @enumFromInt(semantic.nodes.items.len);
    const declaration: graph.GlobalNodeId = @enumFromInt(@intFromEnum(saved_use) + 1);
    try semantic.nodes.appendSlice(allocator, &.{
        .{ .source = source, .ty = integer, .content = .{ .binding_use = saved } },
        .{ .source = source, .ty = null, .content = .{ .binding_declaration = saved } },
    });
    semantic.nodes.items[2].content.comparison.left = saved_use;
    const snapshot_start: u32 = @intCast(semantic.node_refs.items.len);
    try semantic.node_refs.appendSlice(allocator, &.{ declaration, @enumFromInt(7), @enumFromInt(4) });
    semantic.blocks.items[0].nodes = .{ .start = snapshot_start, .len = 3 };
    semantic.nodes.items[1].content = .{ .binding_use = limit };
    field_evidence.unsigned_cells = &.{ .{ .binding = index, .field = 0 }, .{ .binding = limit } };
    field_evidence.model_unsigned_locals = true;
    const snapshot = (try inferWithEvidence(
        &semantic,
        @enumFromInt(0),
        &.{ index, limit },
        &.{},
        field_evidence,
        &context,
        .{},
    )).?;
    try std.testing.expectEqual(admitted, try snapshot.returnDomain(&context));
    try std.testing.expect(snapshot.returns != updated.returns);

    // Repeat at native word scale to exercise the private/public order.
    semantic.types.items[0] = .{ .builtin = .UInt64 };
    var wide_context: decision.Context = .{ .allocator = allocator };
    defer wide_context.deinit();
    const wide = (try inferWithEvidence(
        &semantic,
        @enumFromInt(0),
        &.{ index, limit },
        &.{},
        field_evidence,
        &wide_context,
        .{},
    )).?;
    try std.testing.expectEqual(.no, wide.violates);
    const wide_domain = try wide.returnDomain(&wide_context);
    const Wide = struct {
        index: u64,
        limit: u64,

        pub fn read(self: @This(), encoded: Slot) bool {
            const coordinate = decision.Relation.decodeCoordinate(encoded);
            std.debug.assert(coordinate.phase == .input);
            const ordinal = @intFromEnum(coordinate.slot) - 2;
            const value = if (ordinal % 2 == 0) self.index else self.limit;
            return (value >> @as(u6, @intCast(ordinal / 2))) & 1 != 0;
        }
    };
    for ([_]Wide{
        .{ .index = 0, .limit = 1 },
        .{ .index = 1, .limit = 1 },
        .{ .index = 1 << 63, .limit = std.math.maxInt(u64) },
        .{ .index = std.math.maxInt(u64), .limit = 1 },
    }) |valuation| {
        try std.testing.expectEqual(valuation.index < valuation.limit, wide_context.evaluate(wide_domain, valuation));
    }
    try std.testing.expect(try wide.reachableNodeCount(&wide_context, allocator) < 8192);

    // Interpret the graph's comparison and field store over a selected
    // position. The position is arbitrary and stays fixed across the step.
    field_evidence.extra_slots = 2;
    field_evidence.model_unsigned_locals = false;
    const incoming: Slot = @enumFromInt(2);
    const resident: Slot = @enumFromInt(3);
    const live = try wide_context.variable(decision.Relation.coordinate(resident, .input));
    const has_incoming = try wide_context.variable(decision.Relation.coordinate(incoming, .input));
    semantic.blocks.items[0].nodes = .{ .start = snapshot_start + 2, .len = 1 };
    semantic.nodes.items[2].content.comparison.left = @enumFromInt(0);
    semantic.nodes.items[2].content.comparison.operator = .less_than_or_equal;
    const visible = try ((try inferWithEvidence(
        &semantic,
        @enumFromInt(0),
        &.{ index, limit },
        &.{},
        field_evidence,
        &wide_context,
        .{},
    )).?).returnDomain(&wide_context);
    semantic.nodes.items[2].content.comparison.operator = .not_equal;
    const selected = try ((try inferWithEvidence(
        &semantic,
        @enumFromInt(0),
        &.{ index, limit },
        &.{},
        field_evidence,
        &wide_context,
        .{},
    )).?).returnDomain(&wide_context);
    semantic.nodes.items[2].content.comparison.operator = .equal;
    semantic.nodes.items[1].content = .{ .int_literal = std.math.maxInt(u64) };
    const room = try ((try inferWithEvidence(
        &semantic,
        @enumFromInt(0),
        &.{ index, limit },
        &.{},
        field_evidence,
        &wide_context,
        .{},
    )).?).returnDomain(&wide_context);

    semantic.blocks.items[0].nodes = .{ .start = snapshot_start + 1, .len = 1 };
    const grow = (try inferProduct(
        &semantic,
        @enumFromInt(0),
        &.{ index, limit },
        &.{},
        field_evidence,
        &wide_context,
        arena.allocator(),
        .{},
    )).?;
    var move_writes: [2]decision.Write = undefined;
    const move = try decision.Relation.custodyMoveEffect(incoming, resident, .yes, &move_writes, &wide_context);
    const insert = try Product.fromTransformer(move, &wide_context, arena.allocator());
    // The complementary case transfers custody to a different slot.
    // Projecting that slot out preserves only the consumed input.
    const elsewhere = try Product.fromTransformer(.{ .writes = &.{.{ .slot = incoming, .value = .no }} }, &wide_context, arena.allocator());
    const transfer = try Product.branch(selected, insert, elsewhere, &wide_context, arena.allocator());
    const invariant = try wide_context.select(visible, live, try wide_context.select(live, .no, .yes));
    const pre = try wide_context.select(invariant, try wide_context.select(room, has_incoming, .no), .no);
    const append = try transfer.then(grow.effect, &wide_context, arena.allocator());
    try std.testing.expect(try append.establishes(pre, invariant, &wide_context));
    try std.testing.expect(!try grow.effect.establishes(pre, invariant, &wide_context));
    const observe: Product = .{ .violates = try wide_context.select(visible, try wide_context.select(live, .no, .yes), .no) };
    const premature = try grow.effect.then(observe, &wide_context, arena.allocator());
    try std.testing.expect(!try premature.establishes(pre, .yes, &wide_context));

    const value_field_base: graph.GlobalNodeId = @enumFromInt(semantic.nodes.items.len);
    try semantic.nodes.append(allocator, .{ .source = source, .ty = record, .content = .{ .binding_use = limit } });
    semantic.bindings.items[@intFromEnum(limit)].ty = record;
    semantic.nodes.items[1].content = .{ .struct_field_access = .{
        .value = value_field_base,
        .field_name = .{ .start = 0, .len = 0 },
        .field_index = 0,
    } };
    semantic.nodes.items[2].content.comparison.left = saved_use;
    semantic.nodes.items[2].content.comparison.operator = .greater_than_or_equal;
    semantic.blocks.items[0].nodes = .{ .start = snapshot_start, .len = 3 };
    field_evidence.extra_slots = 0;
    field_evidence.model_unsigned_locals = true;
    field_evidence.unsigned_cells = &.{ .{ .binding = index, .field = 0 }, .{ .binding = limit, .field = 0 } };
    const record_snapshot = (try inferWithEvidence(
        &semantic,
        @enumFromInt(0),
        &.{ index, limit },
        &.{},
        field_evidence,
        &wide_context,
        .{},
    )).?;
    try std.testing.expectEqualDeep(wide, record_snapshot);
    semantic.bindings.items[@intFromEnum(limit)].mutability = .variable;
    try std.testing.expectError(error.InvalidEvidenceCoordinate, inferWithEvidence(
        &semantic,
        @enumFromInt(0),
        &.{ index, limit },
        &.{},
        field_evidence,
        &wide_context,
        .{},
    ));

    semantic.bindings.items[@intFromEnum(limit)].mutability = .constant;
    const copy_callee = (try inferProduct(
        &semantic,
        @enumFromInt(0),
        &.{ index, limit },
        &.{},
        field_evidence,
        &wide_context,
        arena.allocator(),
        .{},
    )).?;
    try semantic.value_fields.append(allocator, .{ .name = .{ .start = 0, .len = 0 }, .value = value_field_base });
    semantic.nodes.items[@intFromEnum(input)].content.struct_value_literal.fields.len = 2;
    const copy_resolved: ResolvedCall = .{
        .callee = callee_fn,
        .effect = copy_callee.effect,
        .formal_count = 2,
        .unsigned_fields = &.{
            .{ .argument = 0, .field = 0, .ty = integer },
            .{ .argument = 1, .field = 0, .ty = integer, .by_value = true },
        },
    };
    const copy_caller = (try inferWithEvidence(
        &semantic,
        caller_body,
        &.{ index, limit },
        &.{copy_resolved},
        field_evidence,
        &wide_context,
        .{},
    )).?;
    try std.testing.expectEqualDeep(record_snapshot, copy_caller);
    // Two by-value parameters can observe the same record. Their
    // envelope and field snapshots agree without aliasing callee storage.
    try semantic.value_fields.append(allocator, .{ .name = .{ .start = 0, .len = 0 }, .value = value_field_base });
    semantic.nodes.items[@intFromEnum(input)].content.struct_value_literal.fields.len = 3;
    const left = try wide_context.variable(@enumFromInt(4));
    const right = try wide_context.variable(@enumFromInt(5));
    const different = try wide_context.select(left, try wide_context.select(right, .no, .yes), right);
    const copied_twice: ResolvedCall = .{
        .callee = callee_fn,
        .effect = try Product.fromTransformer(.{ .violates = different }, &wide_context, arena.allocator()),
        .formal_count = 3,
        .unsigned_fields = &.{
            .{ .argument = 0, .field = 0, .ty = integer },
            .{ .argument = 1, .field = 0, .ty = integer, .by_value = true },
            .{ .argument = 2, .field = 0, .ty = integer, .by_value = true },
        },
    };
    const repeated_copy = (try inferWithEvidence(
        &semantic,
        caller_body,
        &.{ index, limit },
        &.{copied_twice},
        field_evidence,
        &wide_context,
        .{},
    )).?;
    try std.testing.expectEqual(decision.Formula.no, repeated_copy.violates);
    try std.testing.expectEqual(decision.Formula.yes, try repeated_copy.returnDomain(&wide_context));
    semantic.nodes.items[@intFromEnum(input)].content.struct_value_literal.fields.len = 2;
    _ = semantic.value_fields.pop();

    var local_write = copy_resolved;
    const mutate_copy = try Product.fromTransformer(.{ .writes = &.{.{
        .slot = @enumFromInt(3),
        .value = .no,
    }} }, &wide_context, arena.allocator());
    const publish_value = try Product.fromTransformer(.{ .writes = &.{.{
        .slot = @enumFromInt(2),
        .value = try wide_context.variable(@enumFromInt(3)),
    }} }, &wide_context, arena.allocator());
    const mutated = try mutate_copy.then(publish_value, &wide_context, arena.allocator());
    local_write.effect = try local_write.projectCopiedArguments(mutated, &semantic, &wide_context, arena.allocator());
    const copied_write = (try inferWithEvidence(
        &semantic,
        caller_body,
        &.{ index, limit },
        &.{local_write},
        field_evidence,
        &wide_context,
        .{},
    )).?;
    try std.testing.expectEqual(decision.Formula.no, copied_write.violates);
    try std.testing.expectEqual(decision.Formula.yes, try copied_write.returnDomain(&wide_context));
    const frame = try (decision.Relation{ .returns = .yes }).frame(&.{@enumFromInt(3)}, &wide_context);
    try std.testing.expectEqual(decision.Formula.no, try wide_context.select(frame.returns, .no, copied_write.returns));

    const written_bit = try wide_context.variable(decision.Relation.coordinate(@enumFromInt(2), .output));
    try std.testing.expectEqual(decision.Formula.no, try wide_context.select(written_bit, copied_write.returns, .no));

    // The callee observes its formal backing coordinate. The caller
    // maps it to the generation carried by the reference argument.
    const backing_slot: Slot = @enumFromInt(2);
    field_evidence.extra_slots = 1;
    field_evidence.observed_backings = &.{.{ .binding = index, .live = backing_slot }};
    const backing_callee = (try inferProduct(
        &semantic,
        @enumFromInt(0),
        &.{ index, limit },
        &.{},
        field_evidence,
        &wide_context,
        arena.allocator(),
        .{},
    )).?;
    const live_generation = try wide_context.variable(backing_slot);
    const admission_effect = try Product.fromTransformer(.{
        .returns = live_generation,
        .violates = try wide_context.select(live_generation, .no, .yes),
    }, &wide_context, arena.allocator());
    var checked_call = copy_resolved;
    checked_call.observations = &.{.{ .argument = 0 }};
    checked_call.effect = try admission_effect.then(backing_callee.effect, &wide_context, arena.allocator());
    const backing_caller = (try inferProduct(
        &semantic,
        caller_body,
        &.{ index, limit },
        &.{checked_call},
        field_evidence,
        &wide_context,
        arena.allocator(),
        .{},
    )).?;
    const entry_live = try wide_context.variable(decision.Relation.coordinate(backing_slot, .input));
    try std.testing.expectEqual(try wide_context.select(entry_live, .no, .yes), backing_caller.effect.violates);
    field_evidence.observed_backings = &.{};
    try std.testing.expectError(error.UnrepresentedObservation, inferProduct(
        &semantic,
        caller_body,
        &.{ index, limit },
        &.{checked_call},
        field_evidence,
        &wide_context,
        arena.allocator(),
        .{},
    ));

    // Passing a field address uses the observation for that exact
    // projection, not a generic observation of the enclosing record.
    const address_type: graph.GlobalTypeId = @enumFromInt(semantic.types.items.len);
    try semantic.types.append(allocator, .{ .pointer = .{ .child = integer, .mutability = .read_write } });
    const field_address: graph.GlobalNodeId = @enumFromInt(semantic.nodes.items.len);
    try semantic.nodes.append(allocator, .{ .source = source, .ty = address_type, .content = .{ .address_of = @enumFromInt(0) } });
    semantic.value_fields.items[0].value = field_address;
    field_evidence.observed_backings = &.{.{ .binding = index, .live = backing_slot, .field = 0 }};
    checked_call.unsigned_fields = copy_resolved.unsigned_fields[1..];
    checked_call.effect = admission_effect;
    const projected_backing = (try inferProduct(
        &semantic,
        caller_body,
        &.{ index, limit },
        &.{checked_call},
        field_evidence,
        &wide_context,
        arena.allocator(),
        .{},
    )).?;
    try std.testing.expectEqual(try wide_context.select(entry_live, .no, .yes), projected_backing.effect.violates);

    field_evidence.observed_backings = &.{.{ .binding = index, .live = backing_slot }};
    try std.testing.expectError(error.UnrepresentedObservation, inferProduct(
        &semantic,
        caller_body,
        &.{ index, limit },
        &.{checked_call},
        field_evidence,
        &wide_context,
        arena.allocator(),
        .{},
    ));

    field_evidence.observed_backings = &.{.{ .binding = index, .live = backing_slot, .field = 0 }};
    const retired_fn: graph.GlobalFunctionId = @enumFromInt(1);
    const retire_call: graph.GlobalNodeId = @enumFromInt(semantic.nodes.items.len);
    try semantic.nodes.append(allocator, .{ .source = source, .ty = null, .content = .{
        .function_call = .{ .callee = retired_fn, .input = input },
    } });
    const sequence: u32 = @intCast(semantic.node_refs.items.len);
    try semantic.node_refs.appendSlice(allocator, &.{ retire_call, call });
    semantic.blocks.items[@intFromEnum(caller_body)].nodes = .{ .start = sequence, .len = 2 };
    var retire_backing = checked_call;
    retire_backing.callee = retired_fn;
    retire_backing.effect = try Product.fromTransformer(.{ .writes = &.{.{
        .slot = backing_slot,
        .value = .no,
    }} }, &wide_context, arena.allocator());
    const old_view = (try inferProduct(
        &semantic,
        caller_body,
        &.{ index, limit },
        &.{ retire_backing, checked_call },
        field_evidence,
        &wide_context,
        arena.allocator(),
        .{},
    )).?;
    const rejection = try old_view.effect.materialize(&.{}, &wide_context, arena.allocator());
    try std.testing.expectEqual(.yes, rejection.violates);
    try std.testing.expectEqual(.no, rejection.returns);

    retire_backing.effect = try Product.fromTransformer(.{ .writes = &.{.{
        .slot = backing_slot,
        .value = .yes,
    }} }, &wide_context, arena.allocator());
    try std.testing.expectError(error.InvalidEvidenceCoordinate, inferProduct(
        &semantic,
        caller_body,
        &.{ index, limit },
        &.{ retire_backing, checked_call },
        field_evidence,
        &wide_context,
        arena.allocator(),
        .{},
    ));

    // A whole borrowed record can carry a projected lifecycle effect.
    // The validity cell can retire while initialization is restored.
    semantic.value_fields.items[0].value = @enumFromInt(8);
    semantic.blocks.items[@intFromEnum(caller_body)].nodes = .{ .start = sequence + 1, .len = 1 };
    const initialized: Slot = @enumFromInt(3);
    field_evidence.extra_slots = 2;
    field_evidence.observed_backings = &.{.{ .binding = index, .field = 0, .live = backing_slot, .initialized = initialized }};
    const was_initialized = try wide_context.variable(initialized);
    checked_call.observations = &.{.{ .argument = 0, .field = 0, .initialized = true }};
    checked_call.effect = try Product.fromTransformer(.{
        .returns = was_initialized,
        .violates = try wide_context.select(was_initialized, .no, .yes),
        .writes = &.{ .{ .slot = backing_slot, .value = .no }, .{ .slot = initialized, .value = .yes } },
    }, &wide_context, arena.allocator());
    const replaced = (try inferProduct(
        &semantic,
        caller_body,
        &.{ index, limit },
        &.{checked_call},
        field_evidence,
        &wide_context,
        arena.allocator(),
        .{},
    )).?;
    const current = try wide_context.variable(decision.Relation.coordinate(initialized, .input));
    const post = try wide_context.select(entry_live, .no, current);
    try std.testing.expect(try replaced.effect.establishes(current, post, &wide_context));
    try std.testing.expect(!try replaced.effect.establishes(.yes, post, &wide_context));
}

test "safety graph moves a selected choice payload and retires the scrutinee" {
    const a = std.testing.allocator;
    var semantic: graph.GlobalSemanticGraph = .{};
    defer semantic.deinit(a);
    const source: @FieldType(graph.Node, "source") = .{ .file_index = 0, .offset = 0 };
    const name: graph.StringRange = .{ .start = 0, .len = 0 };
    const owner_type: graph.GlobalTypeId = @enumFromInt(0);
    const choice_type: graph.GlobalTypeId = @enumFromInt(1);
    try semantic.types.appendSlice(a, &.{
        .{ .builtin = .UInt8 },
        .{ .structural_choice = .{ .variants = .{ .start = 0, .len = 2 } } },
    });
    try semantic.variants.appendSlice(a, &.{
        .{ .name = name, .source = source, .value = 0 },
        .{ .name = name, .source = source, .value = 1, .payload_type = owner_type },
    });
    const choice: graph.GlobalBindingId = @enumFromInt(0);
    const owner: graph.GlobalBindingId = @enumFromInt(1);
    try semantic.bindings.appendSlice(a, &.{
        .{ .name = name, .source = source, .ty = choice_type, .mutability = .variable },
        .{ .name = name, .source = source, .ty = owner_type, .mutability = .constant },
    });
    try semantic.nodes.appendSlice(a, &.{
        .{ .source = source, .ty = choice_type, .content = .{ .binding_use = choice } },
        .{ .source = source, .ty = null, .content = .{ .switch_statement = @enumFromInt(0) } },
    });
    try semantic.node_refs.appendSlice(a, &.{ @enumFromInt(1), @enumFromInt(1) });
    try semantic.blocks.appendSlice(a, &.{
        .{ .nodes = .{ .start = 0, .len = 1 } },
        .{ .nodes = .{ .start = 0, .len = 0 } },
    });
    try semantic.switch_cases.append(a, .{
        .value = @enumFromInt(0),
        .variant = @enumFromInt(1),
        .body = @enumFromInt(1),
        .payload_binding = owner,
        .payload_mode = .move,
    });
    try semantic.switches.append(a, .{
        .expression = @enumFromInt(0),
        .cases = .{ .start = 0, .len = 1 },
        .default_block = null,
        .exhaustive = false,
    });
    var context: decision.Context = .{ .allocator = a };
    defer context.deinit();
    const scope: []const Slot = &.{ @enumFromInt(0), @enumFromInt(1), @enumFromInt(2), @enumFromInt(3) };
    const evidence: Evidence = .{
        .extra_slots = 2,
        .custody = &.{owner},
        .choice_payloads = &.{.{ .binding = choice, .variant = @enumFromInt(1), .initialized = scope[2], .occupied = scope[3] }},
    };
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const inferred = (try inferProduct(&semantic, @enumFromInt(0), &.{ choice, owner }, &.{}, evidence, &context, arena.allocator(), .{})).?;
    const initialized = try context.variable(scope[2]);
    const tag = try context.variable(scope[0]);
    var storage: [2]decision.Write = undefined;
    const move = try Product.fromTransformer(
        try decision.Relation.custodyMoveEffect(scope[3], scope[1], .yes, &storage, &context),
        &context,
        arena.allocator(),
    );
    const retire = try Product.fromTransformer(.{ .writes = &.{.{ .slot = scope[2], .value = .no }} }, &context, arena.allocator());
    const match_effect = try Product.branch(tag, try move.then(retire, &context, arena.allocator()), .{}, &context, arena.allocator());
    const check = try Product.fromTransformer(.{
        .returns = initialized,
        .violates = try context.select(initialized, .no, .yes),
    }, &context, arena.allocator());
    const expected = try check.then(match_effect, &context, arena.allocator());
    try std.testing.expect(try expected.covers(inferred.effect, &context));
    try std.testing.expect(try inferred.effect.covers(expected, &context));

    // Inspecting the discriminant must require the envelope to remain
    // initialized and must not consume the selected owner.
    {
        const node_count = semantic.nodes.items.len;
        const refs_count = semantic.node_refs.items.len;
        const block_count = semantic.blocks.items.len;
        defer {
            semantic.nodes.items.len = node_count;
            semantic.node_refs.items.len = refs_count;
            semantic.blocks.items.len = block_count;
        }
        try semantic.nodes.appendSlice(a, &.{
            .{ .source = source, .ty = null, .content = .abort_statement },
            .{ .source = source, .ty = null, .content = .{ .if_statement = .{
                .condition = @enumFromInt(0),
                .then_block = @enumFromInt(block_count),
                .else_block = null,
                .choice_test = .{ .choice_value = @enumFromInt(0), .choice_type = choice_type, .variant = @enumFromInt(0), .then_has_variant = true },
            } } },
        });
        try semantic.node_refs.appendSlice(a, &.{ @enumFromInt(node_count), @enumFromInt(node_count + 1) });
        const start_refs: u32 = @intCast(refs_count);
        try semantic.blocks.appendSlice(a, &.{
            .{ .nodes = .{ .start = start_refs, .len = 1 } },
            .{ .nodes = .{ .start = start_refs + 1, .len = 1 } },
        });
        const inspected = (try inferProduct(&semantic, @enumFromInt(block_count + 1), &.{ choice, owner }, &.{}, evidence, &context, arena.allocator(), .{})).?.effect;
        const entry_initialized = try context.variable(decision.Relation.coordinate(scope[2], .input));
        const owner_tag = try context.variable(decision.Relation.coordinate(scope[0], .input));
        try std.testing.expectEqual(try context.select(entry_initialized, owner_tag, .no), try inspected.returnDomain(&context));
        try std.testing.expectEqual(try context.select(entry_initialized, .no, .yes), inspected.violates);
        try std.testing.expect(try inspected.preservesCell(scope[3], &context));
    }

    semantic.blocks.items[0].nodes.len = 2;
    const twice = (try inferProduct(&semantic, @enumFromInt(0), &.{ choice, owner }, &.{}, evidence, &context, arena.allocator(), .{})).?;
    const entry_tag = try context.variable(decision.Relation.coordinate(scope[0], .input));
    try std.testing.expectEqual(.no, try context.select(entry_tag, try twice.effect.returnDomain(&context), .no));
    try std.testing.expectEqual(.no, try context.select(entry_tag, try context.select(twice.effect.violates, .no, .yes), .no));

    try semantic.nodes.appendSlice(a, &.{
        .{ .source = source, .ty = owner_type, .content = .{ .binding_use = owner } },
        .{ .source = source, .ty = owner_type, .content = .{ .move_value = @enumFromInt(2) } },
        .{ .source = source, .ty = choice_type, .content = .{ .choice_literal = .{
            .choice_type = choice_type,
            .variant = @enumFromInt(1),
            .payload = @enumFromInt(3),
        } } },
        .{ .source = source, .ty = null, .content = .{ .assignment = .{ .binding = choice, .value = @enumFromInt(4) } } },
    });
    try semantic.node_refs.append(a, @enumFromInt(5));
    semantic.blocks.items[0].nodes.len = 1;
    semantic.blocks.items[1].nodes = .{ .start = 2, .len = 1 };
    const repacked = (try inferProduct(&semantic, @enumFromInt(0), &.{ choice, owner }, &.{}, evidence, &context, arena.allocator(), .{})).?;
    const owner_ready = try context.select(try context.variable(scope[1]), .no, try context.variable(scope[3]));
    const ready = try context.select(initialized, try context.select(tag, owner_ready, .yes), .no);
    const direct = try Product.fromTransformer(.{
        .returns = ready,
        .violates = try context.select(ready, .no, .yes),
    }, &context, arena.allocator());
    try std.testing.expect(try direct.covers(repacked.effect, &context));
    try std.testing.expect(try repacked.effect.covers(direct, &context));

    const packed_origin: Slot = @enumFromInt(4);
    const unpacked_origin: Slot = @enumFromInt(5);
    var tracked_evidence = evidence;
    tracked_evidence.extra_slots = 4;
    tracked_evidence.custody_origins = &.{
        .{ .binding = choice, .classes = &.{packed_origin} },
        .{ .binding = owner, .classes = &.{unpacked_origin} },
    };
    const with_origin = (try inferWithEvidence(&semantic, @enumFromInt(0), &.{ choice, owner }, &.{}, tracked_evidence, &context, .{})).?;
    const before = try context.variable(decision.Relation.coordinate(packed_origin, .input));
    const after = try context.variable(decision.Relation.coordinate(packed_origin, .output));
    const changed = try context.select(before, try context.select(after, .no, .yes), after);
    try std.testing.expectEqual(.no, try context.select(changed, with_origin.returns, .no));
    const temporary_origin = try context.variable(decision.Relation.coordinate(unpacked_origin, .input));
    const selected_tag = try context.variable(decision.Relation.coordinate(scope[0], .input));
    const residual = try context.select(selected_tag, temporary_origin, .no);
    const permitted_origins = try context.select(residual, .no, try direct.returnDomain(&context));
    try std.testing.expectEqual(permitted_origins, try with_origin.returnDomain(&context));

    const private_binding_evidence: Evidence = .{
        .extra_slots = 2,
        .choice_payloads = &.{.{ .binding = choice, .variant = @enumFromInt(1), .initialized = scope[1], .occupied = scope[2] }},
    };
    const private_binding = (try inferProduct(&semantic, @enumFromInt(0), &.{choice}, &.{}, private_binding_evidence, &context, arena.allocator(), .{})).?;
    const private_ready = try context.select(
        try context.variable(scope[1]),
        try context.select(tag, try context.variable(scope[2]), .yes),
        .no,
    );
    const expected_private = try Product.fromTransformer(.{
        .returns = private_ready,
        .violates = try context.select(private_ready, .no, .yes),
    }, &context, arena.allocator());
    try std.testing.expectEqual(@as(usize, 3), private_binding.width);
    try std.testing.expect(try expected_private.covers(private_binding.effect, &context));
    try std.testing.expect(try private_binding.effect.covers(expected_private, &context));

    var inferred_origins = private_binding_evidence;
    inferred_origins.extra_slots = 3;
    inferred_origins.custody_origins = &.{.{ .binding = choice, .classes = &.{@enumFromInt(3)} }};
    const hidden_origin = (try inferProduct(&semantic, @enumFromInt(0), &.{choice}, &.{}, inferred_origins, &context, arena.allocator(), .{})).?;
    try std.testing.expectEqual(@as(usize, 4), hidden_origin.width);
    try std.testing.expect(try hidden_origin.effect.preservesCell(@enumFromInt(3), &context));
    try std.testing.expectEqual(try private_binding.effect.returnDomain(&context), try hidden_origin.effect.returnDomain(&context));

    semantic.blocks.items[1].nodes.len = 0;
    const unreleased = (try inferProduct(&semantic, @enumFromInt(0), &.{choice}, &.{}, private_binding_evidence, &context, arena.allocator(), .{})).?;
    try std.testing.expectEqual(.no, try context.select(entry_tag, try unreleased.effect.returnDomain(&context), .no));
    semantic.blocks.items[1].nodes.len = 1;

    const callee: graph.GlobalFunctionId = @enumFromInt(0);
    try semantic.nodes.appendSlice(a, &.{
        .{ .source = source, .ty = null, .content = .{ .struct_value_literal = .{ .fields = .{ .start = 0, .len = 0 } } } },
        .{ .source = source, .ty = choice_type, .content = .{ .function_call = .{ .callee = callee, .input = @enumFromInt(6) } } },
        .{ .source = source, .ty = null, .content = .{ .assignment = .{ .binding = choice, .value = @enumFromInt(7) } } },
    });
    try semantic.node_refs.appendSlice(a, &.{ @enumFromInt(8), @enumFromInt(1) });
    semantic.blocks.items[0].nodes = .{ .start = 3, .len = 2 };
    const returns_owner = try Product.fromTransformer(.{ .writes = &.{
        .{ .slot = @enumFromInt(0), .value = .yes },
        .{ .slot = @enumFromInt(1), .value = .yes },
        .{ .slot = @enumFromInt(2), .value = .yes },
    } }, &context, arena.allocator());
    const returns_empty = try Product.fromTransformer(.{ .writes = &.{
        .{ .slot = @enumFromInt(0), .value = .no },
        .{ .slot = @enumFromInt(1), .value = .yes },
        .{ .slot = @enumFromInt(2), .value = .no },
    } }, &context, arena.allocator());
    const call: ResolvedCall = .{
        .callee = callee,
        .formal_count = 0,
        .effect = try returns_owner.join(returns_empty, &context, arena.allocator()),
        .result_type = choice_type,
        .result_storage = .{ .owning_choice = @enumFromInt(1) },
    };
    const called = (try inferProduct(&semantic, @enumFromInt(0), &.{ choice, owner }, &.{call}, evidence, &context, arena.allocator(), .{})).?;
    var origin_call = call;
    origin_call.result_origin_count = 1;
    const produce_origin = try Product.fromTransformer(.{ .writes = &.{.{
        .slot = @enumFromInt(3),
        .value = .yes,
    }} }, &context, arena.allocator());
    const clear_origin = try Product.fromTransformer(.{ .writes = &.{.{
        .slot = @enumFromInt(3),
        .value = .no,
    }} }, &context, arena.allocator());
    const origin_owner = try returns_owner.then(produce_origin, &context, arena.allocator());
    const origin_empty = try returns_empty.then(clear_origin, &context, arena.allocator());
    origin_call.effect = try origin_owner.join(origin_empty, &context, arena.allocator());
    const origin_result = (try inferProduct(&semantic, @enumFromInt(0), &.{ choice, owner }, &.{origin_call}, tracked_evidence, &context, arena.allocator(), .{})).?;
    const tagged_result = try origin_result.effect.selectOutcome(entry_tag, &context, arena.allocator());
    const output_origin = try context.variable(decision.Relation.coordinate(packed_origin, .input));
    const returning = try tagged_result.returnDomain(&context);
    try std.testing.expect(returning != .no);
    try std.testing.expect(try tagged_result.establishes(returning, output_origin, &context));
    // A caller slot with residual provenance is not vacant even when its
    // custody bit is clear. Result installation must not overwrite it.
    try std.testing.expectEqual(.no, try context.select(output_origin, returning, .no));
    try std.testing.expect(!try tagged_result.establishes(output_origin, .yes, &context));
    try std.testing.expectError(error.UnrepresentedObservation, inferProduct(
        &semantic,
        @enumFromInt(0),
        &.{ choice, owner },
        &.{origin_call},
        evidence,
        &context,
        arena.allocator(),
        .{},
    ));
    const selected_result = try called.effect.selectOutcome(entry_tag, &context, arena.allocator());
    const old_occupied = try context.variable(decision.Relation.coordinate(scope[3], .input));
    try std.testing.expect(!try selected_result.establishes(old_occupied, .yes, &context));
    const empty_entry = try context.select(
        try context.variable(decision.Relation.coordinate(scope[3], .input)),
        .no,
        try context.select(try context.variable(decision.Relation.coordinate(scope[1], .input)), .no, .yes),
    );
    try std.testing.expectEqual(empty_entry, try selected_result.returnDomain(&context));
    try std.testing.expect(try selected_result.establishes(empty_entry, try context.variable(decision.Relation.coordinate(scope[3], .input)), &context));
    var stray_origin_call = origin_call;
    stray_origin_call.effect = try returns_empty.then(produce_origin, &context, arena.allocator());
    const stray_origin = (try inferProduct(&semantic, @enumFromInt(0), &.{ choice, owner }, &.{stray_origin_call}, tracked_evidence, &context, arena.allocator(), .{})).?;
    try std.testing.expectEqual(.no, try stray_origin.effect.returnDomain(&context));
    try std.testing.expectEqual(.yes, stray_origin.effect.violates);

    var inconsistent_call = call;
    inconsistent_call.effect = try Product.fromTransformer(.{ .writes = &.{
        .{ .slot = @enumFromInt(0), .value = .yes },
        .{ .slot = @enumFromInt(1), .value = .no },
        .{ .slot = @enumFromInt(2), .value = .yes },
    } }, &context, arena.allocator());
    const invalid_result = (try inferProduct(&semantic, @enumFromInt(0), &.{ choice, owner }, &.{inconsistent_call}, evidence, &context, arena.allocator(), .{})).?;
    try std.testing.expectEqual(.no, try invalid_result.effect.returnDomain(&context));
    try std.testing.expectEqual(.yes, invalid_result.effect.violates);

    // The other alternative can carry ordinary data without acquiring
    // custody. Move its binding once and reconstruct the same choice.
    semantic.variants.items[0].payload_type = owner_type;
    const data: graph.GlobalBindingId = @enumFromInt(semantic.bindings.items.len);
    try semantic.bindings.append(a, .{ .name = name, .source = source, .ty = owner_type, .mutability = .constant });
    try semantic.nodes.appendSlice(a, &.{
        .{ .source = source, .ty = owner_type, .content = .{ .binding_use = data } },
        .{ .source = source, .ty = owner_type, .content = .{ .move_value = @enumFromInt(9) } },
        .{ .source = source, .ty = choice_type, .content = .{ .choice_literal = .{
            .choice_type = choice_type,
            .variant = @enumFromInt(0),
            .payload = @enumFromInt(10),
        } } },
        .{ .source = source, .ty = null, .content = .{ .assignment = .{ .binding = choice, .value = @enumFromInt(11) } } },
    });
    try semantic.node_refs.appendSlice(a, &.{ @enumFromInt(12), @enumFromInt(12) });
    try semantic.blocks.append(a, .{ .nodes = .{ .start = 5, .len = 1 } });
    semantic.blocks.items[0].nodes = .{ .start = 0, .len = 1 };
    try semantic.switch_cases.append(a, .{
        .value = @enumFromInt(0),
        .variant = @enumFromInt(0),
        .body = @enumFromInt(2),
        .payload_binding = data,
        .payload_mode = .move,
    });
    semantic.switches.items[0].cases.len = 2;
    semantic.switches.items[0].exhaustive = true;
    const both = (try inferProduct(&semantic, @enumFromInt(0), &.{ choice, owner }, &.{}, evidence, &context, arena.allocator(), .{})).?;
    const error_domain = try context.select(entry_tag, .no, try both.effect.returnDomain(&context));
    const was_initialized = try context.variable(decision.Relation.coordinate(scope[2], .input));
    const expected_error = try context.select(entry_tag, .no, try context.select(old_occupied, .no, was_initialized));
    try std.testing.expectEqual(expected_error, error_domain);
    semantic.blocks.items[2].nodes.len = 2;
    const repeat = (try inferProduct(&semantic, @enumFromInt(0), &.{ choice, owner }, &.{}, evidence, &context, arena.allocator(), .{})).?;
    try std.testing.expectEqual(.no, try context.select(entry_tag, .no, try repeat.effect.returnDomain(&context)));
    try std.testing.expectEqual(.no, try context.select(expected_error, try context.select(repeat.effect.violates, .no, .yes), .no));

    const destination: graph.GlobalBindingId = @enumFromInt(semantic.bindings.items.len);
    try semantic.bindings.append(a, .{ .name = name, .source = source, .ty = choice_type, .mutability = .variable });
    const move_node: graph.GlobalNodeId = @enumFromInt(semantic.nodes.items.len);
    try semantic.nodes.append(a, .{ .source = source, .ty = choice_type, .content = .{ .move_value = @enumFromInt(0) } });
    const assignment_node: graph.GlobalNodeId = @enumFromInt(semantic.nodes.items.len);
    try semantic.nodes.append(a, .{ .source = source, .ty = null, .content = .{ .assignment = .{ .binding = destination, .value = move_node } } });
    const start: u32 = @intCast(semantic.node_refs.items.len);
    try semantic.node_refs.appendSlice(a, &.{ assignment_node, assignment_node });
    semantic.blocks.items[0].nodes = .{ .start = start, .len = 1 };
    const forwarding: Evidence = .{
        .extra_slots = 4,
        .choice_payloads = &.{
            .{ .binding = choice, .variant = @enumFromInt(1), .initialized = @enumFromInt(2), .occupied = @enumFromInt(3) },
            .{ .binding = destination, .variant = @enumFromInt(1), .initialized = @enumFromInt(4), .occupied = @enumFromInt(5) },
        },
    };
    const forwarded_choice = (try inferProduct(&semantic, @enumFromInt(0), &.{ choice, destination }, &.{}, forwarding, &context, arena.allocator(), .{})).?;
    const forwarded_tag = try context.variable(decision.Relation.coordinate(@enumFromInt(1), .input));
    const target_vacant = try context.select(try context.variable(decision.Relation.coordinate(@enumFromInt(5), .input)), .no, .yes);
    const removed = try context.select(was_initialized, .no, try context.select(old_occupied, .no, .yes));
    for ([_]bool{ false, true }) |owns| {
        const source_ready = try context.select(entry_tag, if (owns) old_occupied else .no, if (owns) .no else try context.select(old_occupied, .no, .yes));
        const pre = try context.select(source_ready, try context.select(was_initialized, target_vacant, .no), .no);
        const payload_ready = if (owns) try context.select(target_vacant, .no, .yes) else target_vacant;
        const result_ready = try context.select(try context.variable(decision.Relation.coordinate(@enumFromInt(4), .input)), payload_ready, .no);
        const post = try context.select(removed, try context.select(forwarded_tag, if (owns) result_ready else .no, if (owns) .no else result_ready), .no);
        try std.testing.expectEqual(.no, try context.select(try forwarded_choice.effect.returnDomain(&context), .no, pre));
        try std.testing.expect(try forwarded_choice.effect.establishes(pre, post, &context));
    }
    var callee_evidence = forwarding;
    callee_evidence.fresh_result = destination;
    const callee_choice = (try inferProduct(&semantic, @enumFromInt(0), &.{ choice, destination }, &.{}, callee_evidence, &context, arena.allocator(), .{})).?;
    for ([_]Slot{ @enumFromInt(1), @enumFromInt(4), @enumFromInt(5) }) |cell| {
        try std.testing.expect(!try callee_choice.effect.readsEntry(cell, &context, a));
    }
    const source_consistent = try context.select(entry_tag, old_occupied, try context.select(old_occupied, .no, .yes));
    const callee_ready = try context.select(was_initialized, source_consistent, .no);
    try std.testing.expectEqual(callee_ready, try callee_choice.effect.returnDomain(&context));

    semantic.blocks.items[0].nodes.len = 0;
    const unwritten = (try inferProduct(&semantic, @enumFromInt(0), &.{ choice, destination }, &.{}, callee_evidence, &context, arena.allocator(), .{})).?;
    try std.testing.expectEqual(.no, try unwritten.effect.returnDomain(&context));
    try std.testing.expectEqual(.yes, unwritten.effect.violates);

    semantic.blocks.items[0].nodes.len = 2;
    const forwarded_twice = (try inferProduct(&semantic, @enumFromInt(0), &.{ choice, destination }, &.{}, forwarding, &context, arena.allocator(), .{})).?;
    try std.testing.expectEqual(.no, try forwarded_twice.effect.returnDomain(&context));
    try std.testing.expectEqual(.yes, forwarded_twice.effect.violates);
}

test "safety checked indices prove separation only within the same backing snapshot" {
    const a = std.testing.allocator;
    var semantic: graph.GlobalSemanticGraph = .{};
    defer semantic.deinit(a);
    const location: @FieldType(graph.Node, "source") = .{ .file_index = 0, .offset = 0 };
    const index_type: graph.GlobalTypeId = @enumFromInt(0);
    const reference_type: graph.GlobalTypeId = @enumFromInt(1);
    try semantic.types.appendSlice(a, &.{
        .{ .builtin = .UIntNative },
        .{ .pointer = .{ .child = index_type, .mutability = .read_write } },
    });
    try semantic.nodes.appendSlice(a, &.{
        .{ .source = location, .ty = index_type, .content = .{ .int_literal = 0 } },
        .{ .source = location, .ty = index_type, .content = .{ .int_literal = 1 } },
        .{ .source = location, .ty = reference_type, .content = .{ .binding_use = @enumFromInt(0) } },
    });
    var context: decision.Context = .{ .allocator = a };
    defer context.deinit();
    // Literal comparisons need only the graph and decision context.
    var domain: Domain = undefined;
    domain.result_prefix_slots = 0;
    domain.fresh_unsigned_result = null;
    domain.storage_authorizations = &.{};
    domain.track_owner_fields = false;
    domain.semantic = &semantic;
    domain.context = &context;
    const actual: graph.ValueField = .{ .name = .{ .start = 0, .len = 0 }, .value = @enumFromInt(2) };
    const backing: graph.GlobalBindingId = @enumFromInt(0);
    const first: EstablishedSlot = .{
        .raw_slot = @enumFromInt(2),
        .allocation = @enumFromInt(2),
        .index = @enumFromInt(0),
        .evaluation = @enumFromInt(2),
        .uninterrupted = true,
    };
    var second = first;
    second.index = @enumFromInt(1);
    var unindexed = first;
    unindexed.index = null;
    try std.testing.expectError(error.UnprovedSeparation, domain.separateIndexedSlots(&.{ actual, actual }, .{ backing, backing }, .{ unindexed, second }));
    try std.testing.expectEqual(decision.Formula.yes, try domain.separateIndexedSlots(&.{ actual, actual }, .{ backing, backing }, .{ first, second }));
    try std.testing.expectEqual(decision.Formula.no, try domain.separateIndexedSlots(&.{ actual, actual }, .{ backing, backing }, .{ first, first }));
    try std.testing.expectError(error.UnprovedSeparation, domain.separateIndexedSlots(&.{ actual, actual }, .{ backing, @enumFromInt(1) }, .{ first, second }));
    var interrupted = first;
    interrupted.uninterrupted = false;
    second.uninterrupted = false;
    try std.testing.expectError(error.UnprovedSeparation, domain.separateIndexedSlots(&.{ actual, actual }, .{ backing, backing }, .{ interrupted, second }));
}

test "safety checked reference establishment requires both live input observations" {
    const a = std.testing.allocator;
    var semantic: graph.GlobalSemanticGraph = .{};
    defer semantic.deinit(a);
    const location: @FieldType(graph.Node, "source") = .{ .file_index = 0, .offset = 0 };
    const name: @FieldType(graph.ValueField, "name") = .{ .start = 0, .len = 0 };
    const uint: graph.GlobalTypeId = @enumFromInt(0);
    const reference: graph.GlobalTypeId = @enumFromInt(1);
    try semantic.types.appendSlice(a, &.{
        .{ .builtin = .UIntNative },
        .{ .pointer = .{ .child = uint, .mutability = .read_write } },
    });
    try semantic.functions.append(a, .{
        .declaration = @enumFromInt(0),
        .input = .{ .start = 0, .len = 4 },
        .output = .{ .start = 4, .len = 1 },
        .safety_primitive = .establish_allocation_slot,
    });
    for (0..2) |_| try semantic.bindings.append(a, .{ .name = name, .source = location, .ty = reference, .mutability = .constant });
    try semantic.bindings.append(a, .{ .name = name, .source = location, .ty = reference, .mutability = .variable, .initialization = @enumFromInt(4) });
    for ([_]u32{ 0, 2, 1, 2 }) |index|
        try semantic.value_fields.append(a, .{ .name = name, .value = @enumFromInt(index) });
    try semantic.nodes.appendSlice(a, &.{
        .{ .source = location, .ty = reference, .content = .{ .binding_use = @enumFromInt(0) } },
        .{ .source = location, .ty = reference, .content = .{ .binding_use = @enumFromInt(1) } },
        .{ .source = location, .ty = uint, .content = .{ .int_literal = 0 } },
        .{ .source = location, .ty = null, .content = .{ .struct_value_literal = .{ .fields = .{ .start = 0, .len = 4 } } } },
        .{ .source = location, .ty = reference, .content = .{ .function_call = .{ .callee = @enumFromInt(0), .input = @enumFromInt(3) } } },
        .{ .source = location, .ty = null, .content = .{ .binding_declaration = @enumFromInt(2) } },
    });
    const statement: graph.GlobalNodeId = @enumFromInt(5);
    try semantic.node_refs.append(a, statement);
    try semantic.blocks.append(a, .{ .nodes = .{ .start = 0, .len = 1 } });
    var context: decision.Context = .{ .allocator = a };
    defer context.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const first: Slot = @enumFromInt(2);
    const second: Slot = @enumFromInt(3);
    const evidence: Evidence = .{
        .extra_slots = 2,
        .observed_backings = &.{ .{ .binding = @enumFromInt(0), .live = first }, .{ .binding = @enumFromInt(1), .live = second } },
    };
    const inferred = (try inferStatementSequence(&semantic, @enumFromInt(0), &.{statement}, &.{ @enumFromInt(0), @enumFromInt(1) }, &.{}, evidence, &context, arena.allocator())).?;
    const left = try context.variable(decision.Relation.coordinate(first, .input));
    const right = try context.variable(decision.Relation.coordinate(second, .input));
    const live = try context.select(left, right, .no);
    try std.testing.expectEqual(live, try inferred.effect.returnDomain(&context));
    try std.testing.expectEqual(try context.select(live, .no, .yes), inferred.effect.violates);
}

test "safety registered allocation separation resolves both evaluated receipts" {
    const a = std.testing.allocator;
    var semantic: graph.GlobalSemanticGraph = .{};
    defer semantic.deinit(a);
    const location: @FieldType(graph.Node, "source") = .{ .file_index = 0, .offset = 0 };
    try semantic.functions.append(a, .{
        .declaration = @enumFromInt(0),
        .input = .{ .start = 0, .len = 2 },
        .output = .{ .start = 0, .len = 0 },
        .safety_primitive = .trust_disjoint_allocations,
    });
    const first: graph.GlobalNodeId = @enumFromInt(0);
    const second: graph.GlobalNodeId = @enumFromInt(1);
    const call: graph.GlobalNodeId = @enumFromInt(3);
    const name: @FieldType(graph.ValueField, "name") = .{ .start = 0, .len = 0 };
    try semantic.value_fields.appendSlice(a, &.{ .{ .name = name, .value = first }, .{ .name = name, .value = second } });
    try semantic.nodes.appendSlice(a, &.{
        .{ .source = location, .ty = null, .content = .{ .binding_use = @enumFromInt(0) } },
        .{ .source = location, .ty = null, .content = .{ .binding_use = @enumFromInt(1) } },
        .{ .source = location, .ty = null, .content = .{ .struct_value_literal = .{ .fields = .{ .start = 0, .len = 2 } } } },
        .{ .source = location, .ty = null, .content = .{ .function_call = .{ .callee = @enumFromInt(0), .input = @enumFromInt(2) } } },
    });
    try std.testing.expectEqualDeep(CheckedOperands{ .allocations = .{ first, second } }, checkedOperands(&semantic, call).?);
    try std.testing.expect(checkedByteRanges(&semantic, call) == null);
    const receipt: graph.GlobalTypeId = @enumFromInt(0);
    const reference: graph.GlobalTypeId = @enumFromInt(1);
    try semantic.types.appendSlice(a, &.{
        .{ .builtin = .UIntNative },
        .{ .pointer = .{ .child = receipt, .mutability = .read_only } },
    });
    for (0..2) |_| try semantic.bindings.append(a, .{
        .name = name,
        .source = location,
        .ty = reference,
        .mutability = .constant,
    });
    try semantic.node_refs.append(a, call);
    try semantic.blocks.append(a, .{ .nodes = .{ .start = 0, .len = 1 } });
    const bindings: []const graph.GlobalBindingId = &.{ @enumFromInt(0), @enumFromInt(1) };
    const left_live: Slot = @enumFromInt(2);
    const right_live: Slot = @enumFromInt(3);
    const separated: Slot = @enumFromInt(4);
    const evidence: Evidence = .{
        .extra_slots = 2,
        .retain_local_observations = true,
        .observed_backings = &.{
            .{ .binding = bindings[0], .live = left_live },
            .{ .binding = bindings[1], .live = right_live },
        },
    };
    var context: decision.Context = .{ .allocator = a };
    defer context.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const inferred = (try inferCallEffect(&semantic, @enumFromInt(0), call, bindings, &.{}, evidence, &context, arena.allocator())).?;
    try std.testing.expectEqual(@as(usize, 5), inferred.width);
    try std.testing.expectEqualSlices(ReservationCheck, &.{.{ .statement = call, .operands = .{ first, second }, .separated = separated }}, inferred.reservation_checks);
    // The consumer resolves the same symbolic backing pair even if it
    // visits the destination before the source.
    semantic.nodes.items[@intFromEnum(first)].ty = reference;
    var consumer: Domain = undefined;
    consumer.result_prefix_slots = 0;
    consumer.fresh_unsigned_result = null;
    consumer.storage_authorizations = &.{};
    consumer.track_owner_fields = false;
    consumer.semantic = &semantic;
    consumer.context = &context;
    consumer.reservation_checks = inferred.reservation_checks;
    const proof = try context.variable(separated);
    try std.testing.expectEqual(proof, try consumer.checkedBackingSeparation(.{ bindings[0], bindings[1] }, first));
    try std.testing.expectEqual(proof, try consumer.checkedBackingSeparation(.{ bindings[1], bindings[0] }, first));
    try std.testing.expectError(error.UnprovedSeparation, consumer.checkedBackingSeparation(.{ bindings[0], bindings[0] }, first));

    {
        const original_nodes = semantic.nodes.items.len;
        const original_values = semantic.value_fields.items.len;
        const original_functions = semantic.functions.items.len;
        const writable: graph.GlobalTypeId = @enumFromInt(semantic.types.items.len);
        defer {
            semantic.nodes.items.len = original_nodes;
            semantic.value_fields.items.len = original_values;
            semantic.functions.items.len = original_functions;
            semantic.nodes.items[@intFromEnum(first)].ty = reference;
            _ = semantic.types.pop();
        }
        try semantic.types.append(a, .{ .pointer = .{ .child = receipt, .mutability = .read_write } });
        semantic.nodes.items[@intFromEnum(first)].ty = writable;
        const converter: graph.GlobalFunctionId = @enumFromInt(original_functions);
        try semantic.functions.append(a, .{
            .declaration = @enumFromInt(0),
            .input = .{ .start = 0, .len = 1 },
            .output = .{ .start = 0, .len = 1 },
            .safety_primitive = .read_reference,
        });
        try semantic.value_fields.append(a, .{ .name = name, .value = first });
        const input: graph.GlobalNodeId = @enumFromInt(original_nodes);
        const converted: graph.GlobalNodeId = @enumFromInt(original_nodes + 1);
        try semantic.nodes.appendSlice(a, &.{
            .{ .source = location, .ty = null, .content = .{ .struct_value_literal = .{ .fields = .{ .start = @intCast(original_values), .len = 1 } } } },
            .{ .source = location, .ty = reference, .content = .{ .function_call = .{ .callee = converter, .input = input } } },
        });
        consumer.reservation_checks = &.{.{ .statement = call, .operands = .{ converted, second }, .separated = separated }};
        try std.testing.expectEqual(proof, try consumer.checkedBackingSeparation(.{ bindings[0], bindings[1] }, first));
        consumer.reservation_checks = inferred.reservation_checks;
    }

    const effect = inferred.effect;
    const left = try context.variable(decision.Relation.coordinate(left_live, .input));
    const right = try context.variable(decision.Relation.coordinate(right_live, .input));
    const ready = try context.select(left, right, .no);
    const separates = try context.variable(decision.Relation.coordinate(separated, .input));
    try std.testing.expectEqual(ready, try effect.returnDomain(&context));
    try std.testing.expectEqual(try context.select(ready, .no, .yes), effect.violates);
    try std.testing.expect(try effect.establishes(ready, separates, &context));

    const boolean: graph.GlobalTypeId = @enumFromInt(2);
    try semantic.types.append(a, .{ .builtin = .Bool });
    const condition: graph.GlobalNodeId = @enumFromInt(4);
    const branch: graph.GlobalNodeId = @enumFromInt(5);
    try semantic.nodes.appendSlice(a, &.{
        .{ .source = location, .ty = boolean, .content = .{ .bool_literal = false } },
        .{ .source = location, .ty = null, .content = .{ .if_statement = .{
            .condition = condition,
            .then_block = @enumFromInt(0),
            .else_block = null,
        } } },
    });
    try semantic.node_refs.append(a, branch);
    try semantic.blocks.append(a, .{ .nodes = .{ .start = 1, .len = 1 } });
    const skipped_body = (try inferProduct(&semantic, @enumFromInt(1), bindings, &.{}, evidence, &context, arena.allocator(), .{})).?;
    const skipped = skipped_body.effect;
    const unproved = try context.select(separates, .no, .yes);
    try std.testing.expectEqual(decision.Formula.yes, try skipped.returnDomain(&context));
    try std.testing.expect(try skipped.establishes(separates, unproved, &context));
    const address: graph.GlobalNodeId = @enumFromInt(6);
    try semantic.nodes.append(a, .{ .source = location, .ty = reference, .content = .{ .address_of = second } });
    semantic.bindings.items[1].ty = receipt;
    semantic.nodes.items[@intFromEnum(second)].ty = receipt;
    semantic.value_fields.items[1].value = address;
    var lexical = evidence;
    lexical.observed_backings = evidence.observed_backings[0..1];
    lexical.custody = bindings[1..];
    const current_owner = try context.variable(decision.Relation.coordinate(@enumFromInt(1), .input));
    const lexical_ready = try context.select(left, current_owner, .no);
    const lexical_effect = (try inferCallEffect(&semantic, @enumFromInt(0), call, bindings, &.{}, lexical, &context, arena.allocator())).?.effect;
    try std.testing.expectEqual(lexical_ready, try lexical_effect.returnDomain(&context));
    try std.testing.expectEqual(try context.select(lexical_ready, .no, .yes), lexical_effect.violates);
    try std.testing.expect(try lexical_effect.establishes(lexical_ready, separates, &context));

    // Substituting a fresh lexical borrow binds the callee observation to
    // current custody. It must not require a separate historical live bit.
    semantic.functions.items[0].safety_primitive = .none;
    const modular_guard: ResolvedCall = .{
        .callee = @enumFromInt(0),
        .formal_count = 2,
        .observations = &.{
            .{ .argument = 0, .read_only = true },
            .{ .argument = 1, .read_only = true },
        },
        .effect = try inferred.effect.project(4, &context, arena.allocator()),
    };
    const applied = (try inferCallEffect(&semantic, @enumFromInt(0), call, bindings, &.{modular_guard}, lexical, &context, arena.allocator())).?.effect;
    try std.testing.expectEqual(lexical_ready, try applied.returnDomain(&context));
    try std.testing.expectEqual(try context.select(lexical_ready, .no, .yes), applied.violates);
    semantic.value_fields.items[1].value = first;
    const aliased_read = (try inferCallEffect(&semantic, @enumFromInt(0), call, bindings, &.{modular_guard}, lexical, &context, arena.allocator())).?.effect;
    try std.testing.expectEqual(left, try aliased_read.returnDomain(&context));
    try std.testing.expectEqual(try context.select(left, .no, .yes), aliased_read.violates);
    semantic.value_fields.items[1].value = address;
    semantic.functions.items[0].safety_primitive = .trust_disjoint_allocations;

    const caller_owner: Slot = @enumFromInt(0);
    const caller_proof: Slot = @enumFromInt(1);
    const caller_live: Slot = @enumFromInt(2);
    const instantiated = try lexical_effect.rebaseSparse(
        &.{ null, caller_owner, caller_live, null, caller_proof },
        3,
        &context,
        arena.allocator(),
    );
    const present = try context.variable(decision.Relation.coordinate(caller_owner, .input));
    const valid = try context.variable(decision.Relation.coordinate(caller_live, .input));
    const proved = try context.variable(decision.Relation.coordinate(caller_proof, .input));
    const callable = try context.select(present, valid, .no);
    try std.testing.expectEqual(callable, try instantiated.returnDomain(&context));
    try std.testing.expect(try instantiated.establishes(callable, proved, &context));
    const stale = try Product.fromTransformer(.{ .writes = &.{.{ .slot = caller_live, .value = .no }} }, &context, arena.allocator());
    const after_retirement = try stale.then(instantiated, &context, arena.allocator());
    try std.testing.expectEqual(decision.Formula.no, try after_retirement.returnDomain(&context));
    try std.testing.expectEqual(decision.Formula.yes, after_retirement.violates);

    // A caller can use the proof to admit a bounded write. The
    // write's authority is independent of the guard's read permissions.
    const write_authority: Slot = @enumFromInt(3);
    const written: Slot = @enumFromInt(4);
    const writable = try context.variable(write_authority);
    const separation = try context.variable(caller_proof);
    const write_ready = try context.select(separation, writable, .no);
    const write = try Product.fromTransformer(.{
        .returns = write_ready,
        .violates = try context.select(write_ready, .no, .yes),
        .writes = &.{.{ .slot = written, .value = .yes }},
    }, &context, arena.allocator());
    const guarded_write = try instantiated.then(write, &context, arena.allocator());
    const early_write = try write.then(instantiated, &context, arena.allocator());
    const permitted = try context.variable(decision.Relation.coordinate(write_authority, .input));
    const entered = try context.select(proved, .no, try context.select(callable, permitted, .no));
    const changed = try context.variable(decision.Relation.coordinate(written, .input));
    try std.testing.expect(try guarded_write.establishes(entered, changed, &context));
    try std.testing.expect(!try early_write.establishes(entered, changed, &context));
    const unauthorized = try context.select(permitted, .no, callable);
    try std.testing.expect(!try guarded_write.establishes(unauthorized, .yes, &context));

    const destination: graph.GlobalBindingId = @enumFromInt(2);
    try semantic.bindings.append(a, .{ .name = name, .source = location, .ty = receipt, .mutability = .variable });
    const moved_value: graph.GlobalNodeId = @enumFromInt(7);
    const move: graph.GlobalNodeId = @enumFromInt(8);
    try semantic.nodes.appendSlice(a, &.{
        .{ .source = location, .ty = receipt, .content = .{ .move_value = second } },
        .{ .source = location, .ty = null, .content = .{ .assignment = .{ .binding = destination, .value = moved_value } } },
    });
    try semantic.node_refs.appendSlice(a, &.{ call, move });
    try semantic.blocks.append(a, .{ .nodes = .{ .start = 2, .len = 2 } });
    lexical.observed_backings = &.{.{ .binding = bindings[0], .live = @enumFromInt(3) }};
    lexical.custody = &.{ bindings[1], destination };
    const relocated = (try inferProduct(&semantic, @enumFromInt(2), &.{ bindings[0], bindings[1], destination }, &.{}, lexical, &context, arena.allocator(), .{})).?;
    const destination_owned = try context.variable(decision.Relation.coordinate(@enumFromInt(2), .input));
    const preserved_live = try context.variable(decision.Relation.coordinate(@enumFromInt(3), .input));
    const move_ready = try context.select(preserved_live, try context.select(destination_owned, .no, current_owner), .no);
    const separation_after_move = try context.variable(decision.Relation.coordinate(relocated.reservation_checks[0].separated, .input));
    const absent = try context.select(separation_after_move, .no, .yes);
    const custody_moved = try context.select(current_owner, .no, destination_owned);
    try std.testing.expectEqual(move_ready, try relocated.effect.returnDomain(&context));
    try std.testing.expect(try relocated.effect.establishes(move_ready, try context.select(custody_moved, absent, .no), &context));

    const retire: graph.GlobalFunctionId = @enumFromInt(1);
    try semantic.functions.append(a, .{
        .declaration = @enumFromInt(0),
        .input = .{ .start = 0, .len = 0 },
        .output = .{ .start = 0, .len = 0 },
    });
    try semantic.nodes.appendSlice(a, &.{
        .{ .source = location, .ty = null, .content = .{ .struct_value_literal = .{ .fields = .{ .start = 0, .len = 0 } } } },
        .{ .source = location, .ty = null, .content = .{ .function_call = .{ .callee = retire, .input = @enumFromInt(9) } } },
    });
    try semantic.node_refs.appendSlice(a, &.{ call, @enumFromInt(10) });
    try semantic.blocks.append(a, .{ .nodes = .{ .start = 4, .len = 2 } });
    lexical.observed_backings = evidence.observed_backings[0..1];
    lexical.custody = bindings[1..];
    const retirement = try Product.fromTransformer(.{ .writes = &.{.{ .slot = left_live, .value = .no }} }, &context, arena.allocator());
    const expired = (try inferProduct(&semantic, @enumFromInt(3), bindings, &.{.{
        .callee = retire,
        .effect = retirement,
    }}, lexical, &context, arena.allocator(), .{})).?;
    try std.testing.expectEqual(lexical_ready, try expired.effect.returnDomain(&context));
    try std.testing.expect(try expired.effect.establishes(lexical_ready, unproved, &context));

    const opaque_call = (try inferProduct(&semantic, @enumFromInt(3), bindings, &.{.{
        .callee = retire,
        .effect = .{},
    }}, lexical, &context, arena.allocator(), .{})).?;
    try std.testing.expectEqual(lexical_ready, try opaque_call.effect.returnDomain(&context));
    try std.testing.expect(try opaque_call.effect.establishes(lexical_ready, unproved, &context));

    const renewal = try Product.fromTransformer(.{ .writes = &.{.{ .slot = left_live, .value = .yes }} }, &context, arena.allocator());
    try std.testing.expectError(error.InvalidEvidenceCoordinate, inferProduct(&semantic, @enumFromInt(3), bindings, &.{.{
        .callee = retire,
        .effect = renewal,
    }}, lexical, &context, arena.allocator(), .{}));

    const captured_value: Evidence = .{
        .extra_slots = 1,
        .custody = bindings[1..],
        .value_observations = &.{.{ .storage = @enumFromInt(1), .live = left_live }},
    };
    try std.testing.expectError(error.InvalidEvidenceCoordinate, inferCallEffect(
        &semantic,
        @enumFromInt(3),
        @enumFromInt(10),
        bindings,
        &.{.{ .callee = retire, .effect = renewal }},
        captured_value,
        &context,
        arena.allocator(),
    ));

    const record: graph.GlobalTypeId = @enumFromInt(3);
    const record_ref: graph.GlobalTypeId = @enumFromInt(4);
    try semantic.fields.append(a, .{ .name = name, .source = location, .ty = receipt });
    try semantic.types.appendSlice(a, &.{
        .{ .structural = .{ .fields = .{ .start = 0, .len = 1 } } },
        .{ .pointer = .{ .child = record, .mutability = .read_only } },
    });
    semantic.bindings.items[0].ty = record_ref;
    semantic.nodes.items[@intFromEnum(first)].ty = record_ref;
    const dereferenced: graph.GlobalNodeId = @enumFromInt(@as(u32, @intCast(semantic.nodes.items.len)));
    const field: graph.GlobalNodeId = @enumFromInt(@intFromEnum(dereferenced) + 1);
    const projected: graph.GlobalNodeId = @enumFromInt(@intFromEnum(field) + 1);
    try semantic.nodes.appendSlice(a, &.{
        .{ .source = location, .ty = record, .content = .{ .dereference = .{ .pointer = first, .ty = record, .pointer_type = record_ref } } },
        .{ .source = location, .ty = receipt, .content = .{ .struct_field_access = .{ .value = dereferenced, .field_name = name, .field_index = 0 } } },
        .{ .source = location, .ty = reference, .content = .{ .address_of = field } },
    });
    semantic.value_fields.items[0].value = projected;
    var projected_evidence = lexical;
    projected_evidence.exact_referents = bindings[0..1];
    projected_evidence.observed_backings = &.{.{ .binding = bindings[0], .field = 0, .live = left_live, .initialized = right_live }};
    const projected_effect = (try inferCallEffect(&semantic, @enumFromInt(0), call, bindings, &.{}, projected_evidence, &context, arena.allocator())).?.effect;
    const projected_ready = try context.select(right, lexical_ready, .no);
    try std.testing.expectEqual(projected_ready, try projected_effect.returnDomain(&context));
    try std.testing.expectEqual(try context.select(projected_ready, .no, .yes), projected_effect.violates);
    try std.testing.expect(try projected_effect.establishes(projected_ready, separates, &context));
    var with_enclosing = projected_evidence;
    with_enclosing.extra_slots = 3;
    with_enclosing.observed_backings = &.{
        projected_evidence.observed_backings[0],
        .{ .binding = bindings[0], .live = @enumFromInt(4) },
    };
    const required_enclosing = try context.select(separates, projected_ready, .no);
    const checked_enclosing = (try inferCallEffect(&semantic, @enumFromInt(0), call, bindings, &.{}, with_enclosing, &context, arena.allocator())).?.effect;
    try std.testing.expectEqual(required_enclosing, try checked_enclosing.returnDomain(&context));
    try std.testing.expectEqual(try context.select(required_enclosing, .no, .yes), checked_enclosing.violates);

    // Projected cleanup can follow an immutable handle, but a retargetable
    // handle's initializer is not evidence of its current destination.
    semantic.types.items[@intFromEnum(reference)].pointer.mutability = .read_write;
    const projected_handle: graph.GlobalBindingId = @enumFromInt(semantic.bindings.items.len);
    try semantic.bindings.append(a, .{
        .name = name,
        .source = location,
        .ty = reference,
        .mutability = .constant,
        .initialization = projected,
    });
    const handle_use: graph.GlobalNodeId = @enumFromInt(semantic.nodes.items.len);
    try semantic.nodes.append(a, .{ .source = location, .ty = reference, .content = .{ .binding_use = projected_handle } });
    consumer.observed_backings = projected_evidence.observed_backings;
    try std.testing.expect(consumer.lifecycleProjection(handle_use, null) != null);
    semantic.bindings.items[@intFromEnum(projected_handle)].mutability = .variable;
    try std.testing.expect(consumer.lifecycleProjection(handle_use, null) == null);
    try std.testing.expect(consumer.lifecycleProjection(projected, null) != null);
    consumer.bindings = bindings;
    consumer.footprint = &.{ @enumFromInt(0), @enumFromInt(1) };
    consumer.authority = &.{};
    consumer.local_owners = &.{};
    consumer.scalar_locals = &.{};
    consumer.unsigned_start = 5;
    consumer.local_start = 5;
    consumer.runtime_proof_start = 5;
    const field_backing = consumer.lifecycleProjection(projected, null).?;
    const enclosing_live: Slot = @enumFromInt(4);
    consumer.observed_backings = &.{ field_backing, .{ .binding = bindings[0], .live = enclosing_live } };
    try std.testing.expectEqual(try context.variable(enclosing_live), try consumer.lifecycleAccess(projected, field_backing, true));

    semantic.functions.items[0].safety_primitive = .none;
    try std.testing.expect(checkedOperands(&semantic, call) == null);
}

test "safety choice payload reads and moves require source authority" {
    const a = std.testing.allocator;
    var semantic: graph.GlobalSemanticGraph = .{};
    defer semantic.deinit(a);
    const ty: graph.GlobalTypeId = @enumFromInt(0);
    const binding: graph.GlobalBindingId = @enumFromInt(0);
    const source: @FieldType(graph.Node, "source") = .{ .file_index = 0, .offset = 0 };
    try semantic.types.append(a, .{ .builtin = .UInt8 });
    try semantic.nodes.appendSlice(a, &.{
        .{ .source = source, .ty = ty, .content = .{ .binding_use = binding } },
        .{ .source = source, .ty = ty, .content = .{ .move_value = @enumFromInt(0) } },
    });
    var context: decision.Context = .{ .allocator = a };
    defer context.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var domain: Domain = undefined;
    domain.result_prefix_slots = 0;
    domain.fresh_unsigned_result = null;
    domain.storage_authorizations = &.{};
    domain.scalar_locals = &.{};
    domain.opaque_outputs = &.{};
    domain.opaque_unsigned_inputs = &.{};
    domain.opaque_unsigned_reads = false;
    domain.track_owner_fields = false;
    domain.semantic = &semantic;
    domain.context = &context;
    domain.arena = arena.allocator();
    domain.bindings = &.{binding};
    domain.plain_payloads = &.{binding};
    domain.footprint = &.{ @enumFromInt(0), @enumFromInt(1), @enumFromInt(2) };
    domain.authority = &.{.{ .binding = binding, .read = @enumFromInt(1), .write = @enumFromInt(2) }};
    domain.unsigned_start = 3;
    domain.local_start = 3;
    domain.runtime_proof_start = 3;

    const live = try context.variable(decision.Relation.coordinate(@enumFromInt(0), .input));
    const read = try context.variable(decision.Relation.coordinate(@enumFromInt(1), .input));
    const write = try context.variable(decision.Relation.coordinate(@enumFromInt(2), .input));
    const copy_safe = try context.select(live, read, .no);
    const move_safe = try context.select(copy_safe, write, .no);
    const copied = try domain.evaluatePlainPayload(.{}, @enumFromInt(0));
    const moved = try domain.evaluatePlainPayload(.{}, @enumFromInt(1));
    try std.testing.expectEqual(copy_safe, try copied.returnDomain(&context));
    try std.testing.expectEqual(move_safe, try moved.returnDomain(&context));
    try std.testing.expectEqual(try context.select(move_safe, .no, .yes), moved.violates);
}

test "safety storage consumption requires observation and receipt" {
    const a = std.testing.allocator;
    var context: decision.Context = .{ .allocator = a };
    defer context.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var domain: Domain = undefined;
    domain.context = &context;
    domain.arena = arena.allocator();

    const live_slot: Slot = @enumFromInt(0);
    const available_slot: Slot = @enumFromInt(1);
    const authority_slot: Slot = @enumFromInt(2);
    const authority = try context.variable(authority_slot);
    const effect = try domain.spendStorageAuthorization(.{}, .{
        .live = live_slot,
        .available = available_slot,
    }, authority);
    const live = try context.variable(decision.Relation.coordinate(live_slot, .input));
    const available = try context.variable(decision.Relation.coordinate(available_slot, .input));
    const allowed = try context.variable(decision.Relation.coordinate(authority_slot, .input));
    const ready = try context.select(allowed, try context.select(live, available, .no), .no);
    try std.testing.expectEqual(ready, try effect.returnDomain(&context));
    try std.testing.expectEqual(try context.select(ready, .no, .yes), effect.violates);
    const retired = try context.select(live, .no, try context.select(available, .no, .yes));
    try std.testing.expect(try effect.establishes(ready, retired, &context));
}

test "safety separates field storage from stored referent observations" {
    const binding: graph.GlobalBindingId = @enumFromInt(0);
    const storage: Slot = @enumFromInt(1);
    const referent: Slot = @enumFromInt(2);
    var domain: Domain = undefined;
    domain.observed_backings = &.{
        .{ .binding = binding, .field = 0, .live = referent, .stored_reference = true },
        .{ .binding = binding, .field = 0, .live = storage },
    };

    try std.testing.expectEqual(storage, (try domain.findObservedBacking(binding, 0)).live);
    try std.testing.expectEqual(referent, (try domain.findObservation(binding, 0, true)).live);
}
