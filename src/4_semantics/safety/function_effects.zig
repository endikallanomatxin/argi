//! Lower structured semantic flow into parametric safety effects.
const std = @import("std");
const effect_instruction = @import("effect_instruction.zig");
const Property = effect_instruction.Property;
const ReferenceOperand = effect_instruction.ObservationSource;
const DiagnosticId = effect_instruction.DiagnosticId;
const semantics = @import("relocation_semantics.zig");
const value_shape = @import("value_shape.zig");
const Projection = @import("place.zig").Projection;
const layout_ports = @import("value_ports.zig");
const sameProjectionPath = layout_ports.sameProjectionPath;
const custodyPath = layout_ports.custodyPath;
const CallFrame = @import("call_frame.zig").CallFrame;
const EffectSummary = @import("effect_summary.zig").EffectSummary;

/// A single specialized function's reduced effects in its own coordinates.
/// The publisher owns this interface and graph for the duration of a check.
pub const FunctionEffects = struct {
    const Graph = @import("../global/graph.zig");
    const Site = Graph.GlobalNodeId;
    pub const Port = layout_ports.ValuePort(Graph.GlobalBindingId);
    const OperandPort = layout_ports.ValuePort(Site);

    // The caller supplies the residual responsibility after any opening.
    // Each normal exit publishes its own value of that same root.
    const OpenDomain = struct {
        // The ordinary port that names this role, not the domain witness.
        // The latter also carries the generation registered by its owner.
        selector: ?Property,
        payload: ?Graph.GlobalTypeId,
        // One structural schema, repeated in distinct graph coordinates.
        // Slot identities come from the effect, not the schema.
        incoming: []const OperandPort,
        count: usize,

        // Three observations, the linear remainder and its retention bit.
        // None of these requires an element schema.
        const witnesses = EffectSummary.PopulationHeader.witnesses;
        const header = EffectSummary.PopulationHeader.width;
        fn inputs(self: OpenDomain) usize {
            return header + self.count * self.incoming.len;
        }

        // Layout reserves space for any arm. Only an ordered requirement
        // on this arm can open a caller's population.
        fn opening(incoming: []const OperandPort, allocator: std.mem.Allocator, effect: *const EffectSummary, base: usize) !?usize {
            const requirement = for (incoming, base..) |port, i| {
                if (port.property.kind == .value_occupied and effect.requiresValue(i)) break i;
            } else null;
            if (effect.has_normal_exit) {
                for (incoming, base..) |port, i| {
                    const kind = port.property.kind;
                    if (kind != .value_occupied and kind != .value_custody) continue;
                    if (requirement == null) {
                        if (!effect.exitPreservesEntry(i)) return error.UnsupportedOpaquePayload;
                    } else if (kind == .value_occupied) {
                        if (!effect.exitIsBooleanConstant(i, false)) return error.UnsupportedOpaquePayload;
                    } else if (!try effect.exitProvesVacantCustody(allocator, i, null)) return error.UnsupportedOpaquePayload;
                }
            }
            return requirement;
        }
    };
    // The native ABI erases both buffer types. Preserve them even when
    // reduction removes every read of the payload.
    worker: ?struct { input: Graph.GlobalTypeId, output: ?Graph.GlobalTypeId } = null,
    open_domains: []const OpenDomain = &.{},

    // Ordinary arguments and returns stay in declaration order.
    inputs: []const Port,
    paths: std.heap.ArenaAllocator,
    results: []const Graph.GlobalBindingId,
    outputs: []const Port,
    effects: EffectSummary.Closure,
    diagnostic_sites: []DiagnosticSite,

    fn inputCount(self: *const FunctionEffects) usize {
        var count = self.inputs.len;
        for (self.open_domains) |role| count += role.inputs();
        return count;
    }

    fn permitsEnclosingFootprint(self: *const FunctionEffects, allocator: std.mem.Allocator, graph: *const Graph.GlobalSemanticGraph, name: Graph.StringRange) !bool {
        if (self.open_domains.len != 0) return false;
        var writable = try std.DynamicBitSetUnmanaged.initEmpty(allocator, self.inputs.len);
        defer writable.deinit(allocator);
        var widened = try std.DynamicBitSetUnmanaged.initEmpty(allocator, self.inputs.len);
        defer widened.deinit(allocator);
        // These checks remain in the composed graph. Only the enclosing
        // footprint is substituted. Projected referents retain exact paths.
        for (self.inputs, 0..) |port, i| {
            if (port.projections.len != 0) {
                writable.set(i);
            } else if (std.mem.eql(u8, graph.text(graph.binding(port.binding).name), graph.text(name))) {
                widened.set(i);
                writable.set(i);
            }
        }
        for (self.effects.effects.items) |*effect| {
            if (!effect.requiresOnlyAccess(.{ .writable = &writable, .retains_checks = true })) return false;
            if (try effect.exportsAnyInput(allocator, &widened)) return false;
            if (!effect.has_normal_exit) continue;
            for (self.inputs, 0..) |port, index| {
                // Stored obligations still bind to their exact structural
                // leaves. Discharging one never replaces the enclosing place.
                if (port.property.kind == .execution_receipt and effect.exitHasNoReceipt(index)) continue;
                if (!effect.exitPreservesEntry(index)) return false;
            }
        }
        return true;
    }

    /// Certify that every normal return forwards the same complete
    /// owner, including the observations of each represented field.
    pub fn provesExactMovedInput(self: *const FunctionEffects, source: Graph.GlobalBindingId) bool {
        return self.results.len == 1 and self.provesForwardedResult(self.results[0], source);
    }

    pub fn provesExactReference(self: *const FunctionEffects, result: Graph.GlobalBindingId, source: Graph.GlobalBindingId) bool {
        const origin = self.exactReferenceSource(result) orelse return false;
        return origin.binding == source and origin.projections.len == 0;
    }

    pub fn exactReferenceSource(self: *const FunctionEffects, result: Graph.GlobalBindingId) ?Port {
        return self.exactReferenceSourceAt(result, &.{});
    }

    pub fn exactReferenceSourceAt(self: *const FunctionEffects, result: Graph.GlobalBindingId, path: []const Projection) ?Port {
        if (self.open_domains.len != 0) return null;
        const start = for (self.outputs, self.inputs.len..) |port, coordinate| {
            if (port.binding == result and port.property.kind == .reference_origin and sameProjectionPath(port.projections, path))
                break coordinate;
        } else return null;
        var source: ?Port = null;
        for (self.effects.effects.items) |*effect| {
            if (!effect.has_normal_exit) continue;
            // The three reference properties occupy consecutive ports.
            for ([_]Property.Kind{ .reference_origin, .generation_snapshot, .backing_valid }, start..) |kind, coordinate| {
                const incoming = self.forwardedPort(effect, coordinate, kind) orelse return null;
                if (source) |first| {
                    if (incoming.binding != first.binding or incoming.property.region != first.property.region or
                        !sameProjectionPath(incoming.projections, first.projections)) return null;
                } else source = incoming;
            }
        }
        return source;
    }

    fn forwardedPort(self: *const FunctionEffects, effect: *const EffectSummary, coordinate: usize, kind: Property.Kind) ?Port {
        const named = if (kind == .reference_origin) effect.exitStorageCoordinate(coordinate) else null;
        const entry = named orelse effect.exitEntryCoordinate(coordinate) orelse return null;
        if (entry >= self.inputs.len) return null;
        const incoming = self.inputs[entry];
        if (incoming.property.kind != if (named != null) Property.Kind.generation else kind) return null;
        return incoming;
    }

    // A receipt can move to a different path in the result. Match by
    // entry identity, never by layout, worker or number of receipts.
    fn proveExecutionTransfer(self: *const FunctionEffects, allocator: std.mem.Allocator, result: Graph.GlobalBindingId, source: Graph.GlobalBindingId, active: ?usize) !void {
        const variant = if (active) |tag| self.outputs[tag - self.inputs.len].projections[0].variant else null;
        var represented = false;
        for (self.inputs, 0..) |input, ordinal| {
            if (input.binding != source or input.property.kind != .execution_receipt) continue;
            represented = true;
            effects: for (self.effects.effects.items) |*effect| {
                if (!effect.has_normal_exit) continue;
                if (active) |tag| if (effect.exitIsBooleanConstant(tag, false)) continue;
                // A forwarded inactive leaf is still an absent receipt.
                // Its enclosing tags must follow from the declared outcome.
                for (input.projections, 0..) |step, depth| {
                    if (step != .variant) continue;
                    const tag = active orelse return error.ContractExecutionNotProven;
                    for (self.inputs, 0..) |candidate, index| {
                        if (candidate.binding == source and candidate.property.kind == .variant_tag and
                            sameProjectionPath(candidate.projections, input.projections[0 .. depth + 1]) and
                            effect.exitPreservesEntryControl(tag, index)) break;
                    } else return error.ContractExecutionNotProven;
                }
                if (!effect.exitHasNoReceipt(ordinal)) return error.ContractExecutionNotProven;
                var found = false;
                for (self.outputs, self.inputs.len..) |output, coordinate| {
                    if (output.property.kind != .execution_receipt) continue;
                    switch (try effect.exitEntryRelation(allocator, coordinate, active, ordinal)) {
                        .unreachable_exit => continue :effects,
                        .never => continue,
                        .mixed => return error.ContractExecutionNotProven,
                        .always => {},
                    }
                    if (found or output.binding != result) return error.ContractExecutionNotProven;
                    for (output.projections, 0..) |step, depth| {
                        if (step == .variant and (depth != 0 or variant != step.variant)) return error.ContractExecutionNotProven;
                    }
                    found = true;
                }
                if (!found) return error.ContractExecutionNotProven;
            }
        }
        if (!represented) return error.ContractExecutionNotProven;
    }

    fn proveExecutionCompletion(self: *const FunctionEffects, allocator: std.mem.Allocator, source: Graph.GlobalBindingId, active: ?usize) !void {
        var represented = false;
        for (self.inputs, 0..) |port, entry| {
            if (port.binding != source or port.property.kind != .execution_receipt) continue;
            represented = true;
            for (self.effects.effects.items) |*effect| {
                if (!effect.has_normal_exit) continue;
                if (active) |tag| if (effect.exitIsBooleanConstant(tag, false)) continue;
                if (!effect.exitHasNoReceipt(entry) or !try effect.exitReturnsGrant(allocator, active, entry, .completed))
                    return error.ContractCompletionNotProven;
            }
        }
        if (!represented) return error.ContractCompletionNotProven;
    }

    fn provesForwardedResult(self: *const FunctionEffects, result: Graph.GlobalBindingId, source: Graph.GlobalBindingId) bool {
        if (self.open_domains.len != 0) return false;
        // Require a represented root. An empty projection cannot prove
        // transfer just because there are no remaining fields to check.
        for (self.outputs) |port| {
            if (port.binding == result and port.property.kind == .value_custody and port.projections.len == 0) break;
        } else return false;
        var returns = false;
        for (self.effects.effects.items) |*effect| {
            if (!effect.has_normal_exit) continue;
            returns = true;
            for (self.outputs, self.inputs.len..) |port, coordinate| {
                if (port.binding != result) continue;
                if (port.property.kind == .value_occupied) {
                    if (!effect.exitIsBooleanConstant(coordinate, true)) return false;
                    continue;
                }
                if (port.property.kind == .variant_tag) {
                    const entry = for (self.inputs, 0..) |incoming, index| {
                        if (incoming.binding == source and incoming.property.kind == .variant_tag and sameProjectionPath(incoming.projections, port.projections))
                            break index;
                    } else return false;
                    if (!effect.exitPreservesEntryControl(coordinate, entry)) return false;
                    continue;
                }
                const incoming = self.forwardedPort(effect, coordinate, port.property.kind) orelse return false;
                if (incoming.binding != source or !sameProjectionPath(incoming.projections, port.projections)) return false;
            }
        }
        return returns;
    }

    pub fn deinit(self: *FunctionEffects, allocator: std.mem.Allocator) void {
        self.effects.deinit(allocator);
        allocator.free(self.inputs);
        allocator.free(self.outputs);
        self.paths.deinit();
        allocator.free(self.diagnostic_sites);
    }

    pub const DiagnosticSite = struct {
        operation: ?Site,
        call: ?Site,
        step: u32,
        deferred: ?UnsupportedFlow = null,

        pub const read_generation_step = std.math.maxInt(u32) - 1;
        pub const read_authority_step = std.math.maxInt(u32) - 2;
        pub const read_occupancy_step = std.math.maxInt(u32) - 3;
        pub const write_generation_step = std.math.maxInt(u32) - 4;
        pub const write_authority_step = std.math.maxInt(u32) - 5;
        pub const read_backing_step = std.math.maxInt(u32) - 11;
        pub const write_backing_step = std.math.maxInt(u32) - 12;
        pub const choice_payload_step = std.math.maxInt(u32) - 13;
        pub const move_occupancy_step = std.math.maxInt(u32) - 14;
        pub const output_vacancy_step = std.math.maxInt(u32) - 30;
        pub const output_required_step = std.math.maxInt(u32) - 31;

        pub const execution_separation_step = std.math.maxInt(u32) - 40;
        pub const execution_expiry_step = std.math.maxInt(u32) - 38;
        pub const execution_disposal_step = std.math.maxInt(u32) - 37;
        pub const execution_required_step = std.math.maxInt(u32) - 29;
        pub const receipt_required_step = std.math.maxInt(u32) - 18;
        pub const result_vacancy_step = std.math.maxInt(u32) - 32;
        pub const result_required_step = std.math.maxInt(u32) - 33;
        pub const shared_access_step = std.math.maxInt(u32) - 35;
        pub const recovery_step = std.math.maxInt(u32) - 36;
        pub const initialization_step = std.math.maxInt(u32) - 34;
        pub const receipt_vacancy_step = std.math.maxInt(u32) - 17;
        pub const write_occupancy_step = std.math.maxInt(u32) - 16;
        pub const domain_required_step = std.math.maxInt(u32) - 28;
        pub const member_domain_step = std.math.maxInt(u32) - 41;
        pub const member_occupied_step = std.math.maxInt(u32) - 42;
        pub const member_required_step = std.math.maxInt(u32) - 43;
        pub const member_retained_step = std.math.maxInt(u32) - 44;
        pub const domain_separation_step = std.math.maxInt(u32) - 47;
        pub const member_balance_step = std.math.maxInt(u32) - 46;
        pub const slot_required_step = std.math.maxInt(u32) - 27;
        pub const destroy_occupancy_step = std.math.maxInt(u32) - 26;
        pub const cleanup_retirement_step = std.math.maxInt(u32) - 25;
        pub const separation_step = semantics.separation_step;
    };

    const Snapshots = struct {
        // A use names the result of an evaluation, never its original
        // storage. A choice subject is shared by the tests in its chain.
        const Use = struct { consumer: ?usize, expression: Site };
        const Value = struct {
            coordinate: u32,
            property: Property,
            layout: []const OperandPort = &.{},
            // A plain copy can retain an exact place even though its
            // generation is the one frozen by this evaluation.
            place: ?u32 = null,

            fn rememberPlace(self: *Value, writes: []const effect_instruction.Instruction) void {
                if (writes.len != 1 or writes[0].operation != .observe) return;
                const observation = writes[0].operation.observe;
                if (observation.mode != .copy or observation.source.through != null or
                    observation.source.projection != null or observation.source.originProperty() != null) return;
                const origin = self.leaf(&.{}, .reference_origin) orelse return;
                if (origin.region == observation.destination) self.place = observation.source.region;
            }

            fn leaf(self: Value, path: []const Projection, kind: Property.Kind) ?Property {
                if (self.layout.len == 0) return if (path.len == 0 and self.property.kind == kind) self.property else null;
                return (Publisher.findValuePort(self.layout, self.layout[0].binding, path, kind) orelse return null).property;
            }
        };
        fn evaluated(self: *const Snapshots, expression: Site) ?Value {
            return self.values.get(.{ .consumer = self.consumer, .expression = expression });
        }

        fn atOperand(self: *const Snapshots, graph: *const Graph.GlobalSemanticGraph, operand: Site) ?Slot {
            const node = graph.node(operand).content;
            return if (node == .binding_use) self.coordinates.get(node.binding_use) else null;
        }

        // A selection describes the place. Its users each have an independent
        // graph coordinate for the observation made at their definition.
        const Selection = struct {
            base: Site,
            reverse: []const Projection,
            source: ?ReferenceOperand,
            // The grant belongs to the captured origin, even for a
            // singleton field. Copies retain it through the selection.
            grant: enum { ordinary, shared } = .ordinary,
            owner: ?struct { region: u32, depth: usize } = null,

            fn resolveOwner(selection: *Selection, layout: []const Port) void {
                const root = selection.source orelse return;
                const parent = Port.placeRoot(layout, root.region) orelse return;
                for (layout) |port| {
                    const path = port.ownedPath(parent.binding, parent.property.kind == .generation) orelse continue;
                    if (path.len > selection.reverse.len) continue;
                    for (path, 0..) |step, n| {
                        if (!step.eql(selection.reverse[selection.reverse.len - n - 1])) break;
                    } else {
                        if (selection.owner == null or selection.owner.?.depth < path.len)
                            selection.owner = .{ .region = port.property.region, .depth = path.len };
                    }
                }
            }
        };

        const Slot = struct {
            region: u32,
            selection: ?*Selection = null,
            // Demand for a sharing transition. Its state lives in the graph.
            shareable: bool = false,

            fn observed(self: Slot) !ReferenceOperand {
                const selection = self.selection orelse return error.UnsupportedProjection;
                const source = selection.source orelse return error.UnsupportedBody;
                return .{
                    .region = source.region,
                    .observation = .{ .region = self.region, .kind = .generation_snapshot },
                    .bundle_region = if (selection.owner != null or source.bundle_region != null or selection.grant == .shared) self.region else null,
                };
            }
        };
        arena: std.mem.Allocator,
        values: std.AutoHashMapUnmanaged(Use, Value) = .empty,
        consumer: ?usize = undefined,
        coordinates: std.AutoHashMapUnmanaged(Graph.GlobalBindingId, Slot) = .empty,
        aggregate_ports: []const Port = &.{},
        local_places: []const Port = &.{},
        checked_inputs: std.ArrayList(u32) = .empty,

        fn deinit(self: *Snapshots, allocator: std.mem.Allocator) void {
            self.values.deinit(allocator);
            self.checked_inputs.deinit(allocator);
            self.coordinates.deinit(allocator);
        }
    };

    fn snapshot(snapshots: *const Snapshots, binding: Graph.GlobalBindingId, region: u32) Property {
        return .{ .region = if (snapshots.coordinates.get(binding)) |slot| slot.region else region, .kind = .generation_snapshot };
    }

    pub const UnsupportedFlow = error{ UnsupportedBody, UnsupportedSharing, UnsupportedExecution, UnsupportedCleanup, UnsupportedReplacement, UnsupportedVirtual, UnsupportedVirtualRole, UnsupportedVirtualRequirements, UnsupportedForeign, UnsupportedAcquisition, UnsupportedStorageEstablishment, UnsupportedOpaquePayload, UnsupportedPopulationGrowth, UnsupportedInheritedAccess, UnsupportedProjection, UnsupportedResultType, RecursiveEffect };

    /// Classify known lowering limitations separately from internal failures.
    pub fn unsupportedFlow(err: anyerror) ?UnsupportedFlow {
        return switch (err) {
            error.UnsupportedBody => error.UnsupportedBody,
            error.UnsupportedSharing => error.UnsupportedSharing,
            error.UnsupportedExecution => error.UnsupportedExecution,
            error.UnsupportedCleanup => error.UnsupportedCleanup,
            error.UnsupportedReplacement => error.UnsupportedReplacement,
            error.UnsupportedVirtual => error.UnsupportedVirtual,
            error.UnsupportedVirtualRole => error.UnsupportedVirtualRole,
            error.UnsupportedVirtualRequirements => error.UnsupportedVirtualRequirements,
            error.UnsupportedForeign => error.UnsupportedForeign,
            error.UnsupportedAcquisition => error.UnsupportedAcquisition,
            error.UnsupportedStorageEstablishment => error.UnsupportedStorageEstablishment,
            error.UnsupportedOpaquePayload => error.UnsupportedOpaquePayload,
            error.UnsupportedPopulationGrowth => error.UnsupportedPopulationGrowth,
            error.UnsupportedInheritedAccess => error.UnsupportedInheritedAccess,
            error.UnsupportedProjection => error.UnsupportedProjection,
            error.UnsupportedResultType => error.UnsupportedResultType,
            error.RecursiveEffect => error.RecursiveEffect,
            else => null,
        };
    }

    /// Only the issuing and worker sides need the typed packet. After
    /// erasure the sealed receipt alone identifies the suspended grants.
    fn packetLoan(
        graph: *const Graph.GlobalSemanticGraph,
        scratch: std.mem.Allocator,
        inputs: []const Port,
        receipt: Property,
        diagnostic: DiagnosticId,
        event: union(enum) { lend: DiagnosticId, enter_worker },
    ) !effect_instruction.Instruction {
        const I = effect_instruction.Instruction;
        var grants: std.ArrayList(I.Grant) = .empty;
        var source_found = false;
        for (inputs) |port| {
            if (port.property.kind != .generation) continue;
            const source = port.projections.len == 0;
            if (source) {
                if (source_found) return error.InvalidInterface;
                source_found = true;
                if (event == .enter_worker) continue;
            }
            const shape = value_shape.describe(graph, try layout_ports.declaredType(graph, port));
            if (shape != .reference) return error.InvalidInterface;
            try grants.append(scratch, .{
                .region = port.property.region,
                .mode = if (source or shape.reference.mutability != .read_write) .read else .exclusive,
                .until = if (source) .copied else .completed,
            });
        }
        if (!source_found) return error.InvalidInterface;
        return I.Loan.instruction(.{
            .targets = .{ .many = grants.items },
            .receipt = receipt,
            .phase = if (event == .lend) .lend else .enter_worker,
            .separation = if (event == .lend) event.lend else null,
        }, diagnostic);
    }

    /// One publication session per immutable Semantic Graph.
    pub const Publisher = struct {
        allocator: std.mem.Allocator,
        graph: *const Graph.GlobalSemanticGraph,
        flows: std.AutoHashMapUnmanaged(Graph.GlobalFunctionId, FlowEntry) = .empty,
        failure: ?LoweringFailure = null,
        captures: ?layout_ports.CaptureIndex = null,
        annotations: ?*@import("annotations.zig").Annotations = null,

        pub const LoweringFailure = struct {
            function: Graph.GlobalFunctionId,
            site: ?Site = null,
        };

        const ControlOperand = union(enum) { input: usize, literal: bool };

        fn resolveControl(graph: *const Graph.GlobalSemanticGraph, formals: []const Graph.GlobalBindingId, expression: Graph.GlobalNodeId) !ControlOperand {
            var current = expression;
            for (0..graph.nodes.items.len) |_| {
                switch (graph.node(current).content) {
                    .bool_literal => |value| return .{ .literal = value },
                    .binding_use => |binding| {
                        const local = graph.binding(binding);
                        const ty = graph.semanticType(local.ty);
                        if (local.mutability != .constant or ty != .builtin or ty.builtin != .Bool)
                            return error.UnsupportedBody;
                        if (std.mem.indexOfScalar(Graph.GlobalBindingId, formals, binding)) |index|
                            return .{ .input = index };
                        if (local.deferred_initialization) return error.UnsupportedBody;
                        current = local.initialization orelse return error.UnsupportedBody;
                    },
                    else => return error.UnsupportedBody,
                }
            }
            return error.UnsupportedBody;
        }

        fn forwardedBinding(graph: *const Graph.GlobalSemanticGraph, value: Graph.GlobalNodeId) !Graph.GlobalBindingId {
            return switch (graph.node(value).content) {
                .binding_use => |binding| binding,
                else => error.UnsupportedBody,
            };
        }

        const FlowEntry = union(enum) {
            pending,
            unsupported: struct { reason: UnsupportedFlow, failure: LoweringFailure },
            published: *FunctionEffects,
        };

        pub fn init(allocator: std.mem.Allocator, graph: *const Graph.GlobalSemanticGraph) Publisher {
            return .{ .allocator = allocator, .graph = graph };
        }

        pub fn deinit(self: *Publisher) void {
            const allocator = self.allocator;
            var flows = self.flows.valueIterator();
            while (flows.next()) |entry| {
                if (entry.* != .published) continue;
                const publication = entry.published;
                publication.deinit(allocator);
                allocator.destroy(publication);
            }
            self.flows.deinit(allocator);
            if (self.captures) |*index| index.deinit(allocator);
        }

        pub fn inferFlow(self: *Publisher, function: Graph.GlobalFunctionId) !*const FunctionEffects {
            self.failure = null;
            if (self.flows.get(function)) |entry| return switch (entry) {
                .pending => error.RecursiveEffect,
                .unsupported => |failure| cached: {
                    self.failure = failure.failure;
                    break :cached failure.reason;
                },
                .published => |publication| publication,
            };
            const allocator = self.allocator;
            try self.flows.put(allocator, function, .pending);
            errdefer {
                if (self.flows.get(function).? == .pending) _ = self.flows.remove(function);
            }
            const publication = try allocator.create(FunctionEffects);
            errdefer allocator.destroy(publication);
            publication.* = self.compileFlow(function) catch |err| {
                if (self.failure == null) self.failure = .{ .function = function };
                if (unsupportedFlow(err)) |reason| {
                    self.flows.getPtr(function).?.* = .{ .unsupported = .{ .reason = reason, .failure = self.failure.? } };
                }
                return err;
            };
            self.flows.getPtr(function).?.* = .{ .published = publication };
            return publication;
        }

        // An access-only call can use the enclosing footprint. If the
        // result can retain the selection, evaluate the field observation
        // itself before binding any ports. Cleanup consumes the place.
        pub fn captureArgument(self: *Publisher, call: Site, field: Graph.ValueField) anyerror!bool {
            const node = self.graph.node(field.value);
            const operand = node.content;
            // Parameter substitution needs an actual carrier for a newly
            // constructed value. All captured fields share this evaluation.
            if (operand == .struct_value_literal or operand == .choice_literal)
                return value_shape.transport(self.graph, node.ty orelse return error.UnsupportedBody).carriesState();
            const callee = try self.discoverTarget(call) orelse return false;
            // A computed decision must have a coordinate before substitution.
            // Literals and bindings can already be wired directly.
            if (operand != .binding_use and operand != .bool_literal and
                node.ty != null and @import("../global/types.zig").isBuiltin(self.graph, node.ty.?, .Bool))
                return true;
            if (operand != .address_of or self.graph.node(operand.address_of).content != .struct_field_access or
                self.graph.function(callee).flags.is_deinit) return false;
            const publication = try self.discoverFlow(callee) orelse return false;
            return !try publication.permitsEnclosingFootprint(self.allocator, self.graph, field.name);
        }

        fn referenceBoundary(graph: *const Graph.GlobalSemanticGraph, allocator: std.mem.Allocator, input: []const Graph.GlobalBindingId, ports: *std.ArrayList(Property), boundary: *std.ArrayList(Port), storage_formals: *std.ArrayList(Graph.GlobalBindingId)) !void {
            for (input) |binding| {
                const shape = value_shape.describe(graph, graph.binding(binding).ty);
                if (shape != .reference) continue;
                for (semantics.regionPorts(@intCast(storage_formals.items.len))) |property| {
                    try ports.append(allocator, property);
                    try boundary.append(allocator, .{ .binding = binding, .property = property });
                }
                try storage_formals.append(allocator, binding);
            }
            for (input, 0..) |binding, index| {
                const fact = valueFact(graph, graph.binding(binding).ty);
                if (fact == .boolean or fact == .choice_tag) {
                    const property: Property = .{ .region = @intCast(index), .kind = .control };
                    try ports.append(allocator, property);
                    try boundary.append(allocator, .{ .binding = binding, .property = property });
                }
            }

            for (storage_formals.items, 0..) |binding, region| {
                for ([_]Property.Kind{ .generation_snapshot, .read_authority, .backing_valid }) |kind| {
                    const property: Property = .{ .region = @intCast(region), .kind = kind };
                    try ports.append(allocator, property);
                    try boundary.append(allocator, .{ .binding = binding, .property = property });
                }
            }
        }

        // A declared move and a primitive move have the same ports, including
        // the saved observations. Publish both with the same transfer rules.
        fn publishMoves(self: *Publisher, input: []const Graph.GlobalBindingId, moves: []const MethodContract.Relocation) !FunctionEffects {
            const allocator = self.allocator;
            const graph = self.graph;
            var ports: std.ArrayList(Property) = .empty;
            defer ports.deinit(allocator);
            var boundary: std.ArrayList(Port) = .empty;
            defer boundary.deinit(allocator);
            var refs: std.ArrayList(Graph.GlobalBindingId) = .empty;
            defer refs.deinit(allocator);
            try referenceBoundary(graph, allocator, input, &ports, &boundary, &refs);
            if (refs.items.len != input.len) return error.UnsupportedVirtual;
            var next_region = input.len;
            var paths = std.heap.ArenaAllocator.init(allocator);
            errdefer paths.deinit();
            for (input, 0..) |binding, index| {
                for (moves) |move| {
                    if (index == move.source or index == move.destination) break;
                } else continue;
                const target = value_shape.describe(graph, graph.binding(binding).ty).reference.child;
                if (value_shape.containsObservation(graph, target) and !value_shape.transport(graph, target).movesOwner()) return error.UnsupportedProjection;
                try appendValuePorts(graph, allocator, paths.allocator(), binding, target, &next_region, &ports, &boundary, .contents);
            }
            var operations: std.ArrayList(effect_instruction.Instruction) = .empty;
            defer operations.deinit(allocator);
            for (moves) |move| {
                if (move.source >= input.len or move.destination >= input.len) return error.InvalidInterface;
                try transferPlaces(graph, allocator, boundary.items, input[move.source], input[move.destination], &operations);
            }
            var sites: Sites = .empty;
            defer sites.deinit(allocator);
            for (operations.items) |*op| if (op.diagnostic) |diagnostic| {
                op.diagnostic = try recordDiagnostic(allocator, &sites, null, @intFromEnum(diagnostic));
            };
            const inputs = try boundary.toOwnedSlice(allocator);
            errdefer allocator.free(inputs);
            return publishInstructions(allocator, ports.items, inputs, &.{}, &.{}, paths, sites.keys(), operations.items);
        }

        fn declaredFlow(self: *Publisher, method: Graph.VirtualMethodRegistry) !FunctionEffects {
            const contract = method.safety_contract orelse return error.UnsupportedVirtual;
            return self.declaredStorageFlow(contract, method.effect_inputs, method.receiver_input_index);
        }

        fn declaredStorageFlow(self: *Publisher, contract: MethodContract, formals: Graph.BindingRange, erased_receiver: ?u32) !FunctionEffects {
            // A relocation is an exact transfer. An invalidation is a
            // conservative postcondition, even for an empty method body.
            const moves = contract.relocations.len != 0;
            const retires = contract.invalidates.len != 0;
            if (contract.output_count != 0 or moves == retires or contract.bounded_access or
                contract.isolated or contract.general_conditions) return error.UnsupportedVirtual;
            inline for (@typeInfo(MethodContract).@"struct".fields) |field| {
                if (comptime @typeInfo(field.type) == .pointer and !std.mem.eql(u8, field.name, "relocations") and !std.mem.eql(u8, field.name, "invalidates")) {
                    if (@field(contract, field.name).len != 0) return error.UnsupportedVirtual;
                }
            }
            for (contract.relocations) |move| {
                if (move.source == erased_receiver or move.destination == erased_receiver)
                    return error.UnsupportedVirtual;
            }
            return self.publishMoves(self.graph.binding_refs.items[formals.start..][0..formals.len], contract.relocations);
        }

        fn compileFlow(self: *Publisher, function: Graph.GlobalFunctionId) anyerror!FunctionEffects {
            const allocator = self.allocator;
            const graph = self.graph;
            const signature = graph.function(function);
            if (signature.output.len != signature.output_bindings.len or signature.input.len != signature.input_bindings.len)
                return error.UnsupportedBody;
            const input = graph.binding_refs.items[signature.input_bindings.start..][0..signature.input_bindings.len];
            const results = graph.binding_refs.items[signature.output_bindings.start..][0..signature.output_bindings.len];
            if (signature.safety_primitive == .relocate) {
                if (input.len != 2 or results.len != 0) return error.InvalidInterface;
                return self.publishMoves(input, &.{.{ .source = 0, .destination = 1 }});
            }
            if (signature.flags.is_c_abi) {
                if (!signature.flags.has_declared_body) return self.foreignFlow(signature, input, results);
                // A native value boundary transports data, never implicit
                // storage rights. Validate the full signature before projection
                // can erase an unused capability or pointer.
                if (signature.declared_access != null or signature.flags.is_c_function_pointer)
                    return error.UnsupportedForeign;
                for ([_][]const Graph.GlobalBindingId{ input, results }) |bindings| {
                    for (bindings) |binding| {
                        if (!value_shape.isPlainExecutionStorage(graph, graph.binding(binding).ty))
                            return error.UnsupportedForeign;
                    }
                }
            }
            for (results) |result| {
                const ty = graph.binding(result).ty;
                if (!value_shape.transport(graph, ty).carriesState() and valueFact(graph, ty) == null)
                    return error.UnsupportedResultType;
            }
            var ports: std.ArrayList(Property) = .empty;
            defer ports.deinit(allocator);
            var boundary: std.ArrayList(Port) = .empty;
            defer boundary.deinit(allocator);
            var storage_formals: std.ArrayList(Graph.GlobalBindingId) = .empty;
            defer storage_formals.deinit(allocator);
            try referenceBoundary(graph, allocator, input, &ports, &boundary, &storage_formals);
            var paths: std.heap.ArenaAllocator = .init(allocator);
            errdefer paths.deinit();
            var next_region = storage_formals.items.len;
            var edge_arena = std.heap.ArenaAllocator.init(allocator);
            defer edge_arena.deinit();
            const loan_boundary = signature.safety_primitive;
            if (loan_boundary == .execution_refuse or loan_boundary == .execution_start or loan_boundary == .execution_complete) {
                const start = loan_boundary == .execution_start;
                const join = loan_boundary == .execution_complete;
                if (storage_formals.items.len != 1 + @as(usize, @intFromBool(join)) or results.len != @intFromBool(start))
                    return error.InvalidInterface;
                var sites: Sites = .empty;
                defer sites.deinit(allocator);
                var operations: std.ArrayList(effect_instruction.Instruction) = .empty;
                defer operations.deinit(allocator);
                for (0..storage_formals.items.len) |index| {
                    const region: u32 = @intCast(index);
                    if (start or index != 0) {
                        try requireCapability(allocator, region, &sites, &operations);
                    } else {
                        try requireObservationAccess(allocator, .{ .region = region, .observation = .{ .region = region, .kind = .generation_snapshot } }, null, .{ .value = true }, &sites, &operations);
                    }
                }
                const ty = graph.binding(input[0]).ty;
                try appendValuePorts(graph, allocator, paths.allocator(), input[0], if (start) ty else value_shape.describe(graph, ty).reference.child, &next_region, &ports, &boundary, if (start) .input else .{ .through = &.{.dereference} });
                const leaf = findValuePort(boundary.items, input[0], if (start) &.{} else &.{.dereference}, .execution_receipt) orelse return error.InvalidInterface;
                var outputs: std.ArrayList(Port) = .empty;
                defer outputs.deinit(allocator);
                // The native copy and a refusal both end packet access. Only
                // refusal or synchronization ends the worker's grants.
                if (!join) try operations.append(allocator, effect_instruction.Instruction.releaseLoan(leaf.property, .copied));
                if (start) {
                    const denied = try recordDiagnostic(allocator, &sites, null, DiagnosticSite.execution_required_step);
                    try appendValuePorts(graph, allocator, paths.allocator(), results[0], graph.binding(results[0]).ty, &next_region, &ports, &outputs, .result);
                    // Acceptance requires a live offer and its original
                    // receipt. Move both, even when the native handle is zero.
                    const offer = Port.view(boundary.items, input[0], &.{});
                    for ([_]Property{ try offer.custody(), leaf.property }) |property|
                        try operations.append(allocator, .{ .operation = .{ .property = .{ .target = property, .action = .{ .require_available = true } } }, .diagnostic = denied });
                    for (outputs.items) |port| try operations.append(allocator, vacantValue(port.property) orelse return error.InvalidInterface);
                    try transferEvaluated(allocator, offer, Port.view(outputs.items, results[0], &.{}), .{
                        .source = try recordDiagnostic(allocator, &sites, null, DiagnosticSite.move_occupancy_step),
                        .destination = denied,
                        .carrier = .value,
                    }, &operations);
                } else {
                    try operations.append(allocator, effect_instruction.Instruction.releaseLoan(leaf.property, .completed));
                    try operations.append(allocator, .{ .operation = .{ .property = .{ .target = leaf.property, .action = .clear_receipt } } });
                }
                const inputs = try boundary.toOwnedSlice(allocator);
                errdefer allocator.free(inputs);
                const published = try outputs.toOwnedSlice(allocator);
                errdefer allocator.free(published);
                return publishInstructions(allocator, ports.items, inputs, results, published, paths, sites.keys(), operations.items);
            }
            if (signature.safety_primitive.isExecutionLoan()) {
                const packet = signature.safety_primitive == .execution_lend;
                const restore = signature.safety_primitive == .trusted_execution_complete;
                if (storage_formals.items.len != 1 or input.len != (if (packet or restore) @as(usize, 2) else 1) or
                    results.len != @intFromBool(!restore)) return error.InvalidInterface;
                const payload = value_shape.describe(graph, graph.binding(input[0]).ty).reference.child;
                if (!packet and !value_shape.isPlainValue(graph, payload)) return error.UnsupportedExecution;
                if (packet) try appendValuePorts(graph, allocator, paths.allocator(), input[0], payload, &next_region, &ports, &boundary, .lend);
                var sites: Sites = .empty;
                defer sites.deinit(allocator);
                var operations: std.ArrayList(effect_instruction.Instruction) = .empty;
                defer operations.deinit(allocator);
                // Keep the source readable but stable until the synchronous
                // copy or refusal. Only captures enter the worker branch.
                for (boundary.items) |leaf| {
                    if (leaf.property.kind != .generation) continue;
                    const region = leaf.property.region;
                    if (leaf.projections.len == 0)
                        try appendAccessCheck(allocator, &sites, &operations, null, DiagnosticSite.read_occupancy_step, booleanCheck(region, .occupancy));
                    try requireLiveObservation(allocator, .{ .region = region, .observation = .{ .region = region, .kind = .generation_snapshot } }, null, &sites, &operations);
                }
                var outputs: std.ArrayList(Port) = .empty;
                defer outputs.deinit(allocator);
                const denied = try recordDiagnostic(allocator, &sites, null, DiagnosticSite.execution_required_step);
                if (restore) {
                    try appendValuePorts(graph, allocator, paths.allocator(), input[1], graph.binding(input[1]).ty, &next_region, &ports, &boundary, .input);
                    const receipt = findValuePort(boundary.items, input[1], &.{}, .execution_receipt) orelse return error.InvalidInterface;
                    try operations.append(allocator, try effect_instruction.Instruction.executionLoan(.exclusive, boundary.items[0].property.region, receipt.property, .completed, .require, denied));
                    try operations.append(allocator, effect_instruction.Instruction.releaseLoan(receipt.property, .completed));
                    try operations.append(allocator, .{ .operation = .{ .property = .{ .target = receipt.property, .action = .consume_receipt } }, .diagnostic = denied });
                    const custody = findValuePort(boundary.items, input[1], &.{}, .value_custody) orelse return error.InvalidInterface;
                    try clearOwner(allocator, &operations, ownerPorts(custody.property.region));
                } else {
                    try appendValuePorts(graph, allocator, paths.allocator(), results[0], graph.binding(results[0]).ty, &next_region, &ports, &outputs, .result);
                    const receipt = findValuePort(outputs.items, results[0], &.{}, .execution_receipt) orelse return error.InvalidInterface;
                    // Result slots start vacant. Binding the call checks the actual destination.
                    for (outputs.items) |port| {
                        try operations.append(allocator, vacantValue(port.property) orelse return error.InvalidInterface);
                        const action: effect_instruction.Action = switch (port.property.kind) {
                            .value_occupied => .{ .set = true },
                            .value_custody => .acquire_custody,
                            .execution_receipt => .fresh,
                            else => return error.InvalidInterface,
                        };
                        try operations.append(allocator, .{ .operation = .{ .property = .{ .target = port.property, .action = action } }, .diagnostic = denied });
                    }
                    try operations.append(allocator, if (packet)
                        try packetLoan(graph, edge_arena.allocator(), boundary.items, receipt.property, denied, .{
                            .lend = try recordDiagnostic(allocator, &sites, null, DiagnosticSite.execution_separation_step),
                        })
                    else
                        try effect_instruction.Instruction.executionLoan(.exclusive, boundary.items[0].property.region, receipt.property, .completed, .lend, denied));
                }
                const inputs = try boundary.toOwnedSlice(allocator);
                errdefer allocator.free(inputs);
                const published = try outputs.toOwnedSlice(allocator);
                errdefer allocator.free(published);
                return publishInstructions(allocator, ports.items, inputs, results, published, paths, sites.keys(), operations.items);
            }
            const body = signature.body orelse return error.UnsupportedBody;
            const Flow = @import("structured_flow.zig").Flow;
            const flow = try Flow.lowerWithOperands(allocator, graph, body, self);
            defer flow.deinit(allocator);
            var body_nodes = try @import("../global/reachability.zig").localBodyNodes(allocator, graph, body);
            defer body_nodes.deinit();
            var traversed: Traversals = .empty;
            const traversal_arena = edge_arena.allocator();
            var ingress: ?Graph.GlobalBindingId = null;
            var output_type: ?Graph.GlobalTypeId = null;
            var next_private = graph.bindings.items.len + graph.nodes.items.len + 2;
            var anchors: std.ArrayList(Port) = .empty;
            var field_nodes = body_nodes.keyIterator();
            while (field_nodes.next()) |site| {
                const node = graph.node(site.*);
                if (node.content == .virtualize) {
                    errdefer if (self.failure == null) {
                        self.failure = .{ .function = function, .site = site.* };
                    };
                    const descriptor = graph.virtualizes.items[@intFromEnum(node.content.virtualize)];
                    try self.verifyVirtualDescriptor(descriptor);
                    for (descriptor.domains) |domain| for (domain.paths) |mapping| {
                        const field = try MappedField.resolve(graph, descriptor, mapping) orelse continue;
                        if (field.property(anchors.items, .generation) != null) continue;
                        const path = try traversal_arena.alloc(Projection, field.fields.len);
                        for (path, field.fields) |*step, index| step.* = .{ .field = index };
                        const region = Property.lexicalRegion(std.math.cast(u31, next_private) orelse return error.GraphTooLarge);
                        next_private += 1;
                        try anchors.append(traversal_arena, .{
                            .binding = field.binding,
                            .property = .{ .region = region, .kind = .generation },
                            .projections = path,
                        });
                    };
                }
                if (node.content == .pointer_assignment) {
                    const pointer = graph.node(node.content.pointer_assignment.pointer).content;
                    if (pointer == .binding_use) try traversed.put(traversal_arena, .{ .root = pointer.binding_use }, null);
                }
                if (signature.flags.is_c_abi and node.content == .binding_declaration) {
                    const binding = node.content.binding_declaration;
                    const value = graph.binding(binding).initialization orelse continue;
                    const call = checkedObservationCall(graph, callProjection(graph, value).site) orelse continue;
                    if (graph.function(call.callee).safety_primitive != .execution_input) continue;
                    if (ingress != null or value_shape.describe(graph, graph.binding(binding).ty) != .reference)
                        return error.UnsupportedExecution;
                    ingress = binding;
                    continue;
                }
                if (node.content == .function_call) {
                    const call = node.content.function_call;
                    if (call.callee_value == null and graph.function(call.callee).safety_primitive == .execution_output) {
                        const fields = graph.function(call.callee).input;
                        if (fields.len != 2) return error.InvalidInterface;
                        const ty = graph.fields.items[fields.start + 1].ty;
                        if (!value_shape.isPlainExecutionStorage(graph, ty) or (output_type != null and output_type.? != ty))
                            return error.UnsupportedExecution;
                        output_type = ty;
                    }
                    if (call.callee_value == null)
                        try self.demandForwardedPointees(graph, traversal_arena, call.input, call.callee, &traversed);
                }
                if (node.content == .address_of) {
                    const target = graph.node(node.content.address_of).content;
                    if (target == .binding_use) try traversed.put(traversal_arena, .{ .root = target.binding_use }, null);
                }
                if (node.content == .virtual_call) {
                    const call = graph.virtual_calls.items[@intFromEnum(node.content.virtual_call)];
                    try self.demandForwardedPointees(graph, traversal_arena, call.input, null, &traversed);
                    if (try self.discoverTarget(site.*)) |model| {
                        const fields = graph.function(model).input;
                        if (call.self_input_index >= fields.len) return error.ContractModelNotProven;
                        const role = graph.semanticType(graph.fields.items[fields.start + call.self_input_index].ty);
                        if (role != .pointer or role.pointer.mutability != call.self_permission) return error.ContractModelNotProven;
                        try requestReceiver(graph, traversal_arena, &traversed, call.handle, &.{.dereference}, role.pointer.child);
                        const spec = try self.inferFlow(model);
                        const formals = graph.function(model).input_bindings;
                        const receiver = graph.binding_refs.items[formals.start + call.self_input_index];
                        for (spec.inputs) |port| {
                            if (port.binding != receiver or port.property.kind != .generation) continue;
                            const depth = traversalDepth(port.projections);
                            if (depth <= 1) continue;
                            const path = try std.mem.concat(traversal_arena, Projection, &.{ &.{.dereference}, port.projections[0 .. depth - 1] });
                            try requestReceiver(graph, traversal_arena, &traversed, call.handle, path, role.pointer.child);
                        }
                    }
                }
                if (node.content != .struct_field_access and node.content != .dereference) continue;
                const leaf = value_shape.Value.fromType(graph, node.ty orelse continue);
                if (!leaf.observesStorage() and !value_shape.containsObservation(graph, node.ty.?) and !value_shape.containsCustody(graph, node.ty.?)) continue;
                const receiver = graph.node(try peelFields(graph, site.*, null)).content;
                if (receiver != .dereference) continue;
                const pointer = graph.node(receiver.dereference.pointer).content;
                if (pointer == .binding_use) try traversed.put(traversal_arena, .{ .root = pointer.binding_use }, null);
            }

            // A local copy can expose its source's dependencies. Close
            // demand over definitions in this body, never parameter defaults.
            // This requests ports only. It proves neither equal slot identity
            // nor that a later read still sees the initial value.
            var traversal_index: usize = 0;
            while (traversal_index < traversed.count()) : (traversal_index += 1) {
                const demand = traversed.keys()[traversal_index];
                const binding = demand.root;
                const initializer = graph.binding(binding).initialization orelse continue;
                if (!body_nodes.contains(initializer) or std.mem.indexOfScalar(Graph.GlobalBindingId, input, binding) != null) continue;
                if (demand.projections.len != 0) {
                    const role = traversed.values()[traversal_index];
                    try requestReceiver(graph, traversal_arena, &traversed, initializer, demand.projections[0 .. demand.projections.len - 1], role);
                    continue;
                }
                const value = graph.node(initializer).content;
                const source = if (value == .move_value) graph.node(value.move_value).content else value;
                if (source == .binding_use) try traversed.put(traversal_arena, .{ .root = source.binding_use }, null);
            }

            // The typed buffer is an extra symbolic parameter. The native
            // invocation contains no storage rights. Bind those separately
            // and require a handoff even if no payload field is read.
            if (ingress) |binding| {
                const region = std.math.cast(u30, next_region) orelse return error.GraphTooLarge;
                next_region += 1;
                for ([1]Property{.{ .region = region, .kind = .execution_receipt }} ++ referentPorts(region)) |property| {
                    try ports.append(allocator, property);
                    try boundary.append(allocator, .{ .binding = binding, .property = property });
                }
            }

            // The output belongs to the invocation, independently of the
            // input payload. All publication sites address the same slot.
            const output_slot: ?Property = if (output_type != null) blk: {
                if (ingress == null or input.len != 1) return error.UnsupportedExecution;
                const region = std.math.cast(u30, next_region) orelse return error.GraphTooLarge;
                next_region += 1;
                for (referentPorts(region)) |property| {
                    try ports.append(allocator, property);
                    try boundary.append(allocator, .{ .binding = input[0], .property = property });
                }
                break :blk .{ .region = region, .kind = .occupancy };
            } else null;

            const value_inputs = if (ingress) |binding|
                try std.mem.concat(paths.allocator(), Graph.GlobalBindingId, &.{ input, &.{binding} })
            else
                input;
            for (value_inputs) |binding| {
                const ty = graph.binding(binding).ty;
                const input_transport = value_shape.transport(graph, ty);
                const owner = input_transport.movesOwner();
                const shape = value_shape.describe(graph, ty);
                for (traversed.keys(), traversed.values()) |place, role| {
                    if (place.root != binding) continue;
                    if (place.projections.len == 0) continue;
                    const receiver = try layout_ports.projectedType(graph, binding, place.projections, role);
                    if (value_shape.describe(graph, receiver) != .record) continue;
                    const first = boundary.items.len;
                    try appendValuePorts(graph, allocator, paths.allocator(), binding, receiver, &next_region, &ports, &boundary, .{ .through = place.projections });
                    for (boundary.items[first..]) |*port| port.receiver_role = role;
                }
                if (traversed.contains(.{ .root = binding }) and (shape == .reference or shape == .virtual)) {
                    const target = if (shape == .reference) shape.reference.child else ty;
                    const child = value_shape.describe(graph, target);
                    const prefix: []const Projection = if (shape == .reference) &.{.dereference} else &.{};
                    if (child == .record or child == .virtual)
                        try appendValuePorts(graph, allocator, paths.allocator(), binding, target, &next_region, &ports, &boundary, .{ .through = prefix });
                    if (shape == .virtual) continue;
                }
                if (!owner and shape == .choice and input_transport.observations) {
                    if (input_transport.custody) return error.UnsupportedBody;
                } else if (!owner and shape != .record and shape != .virtual) continue;
                try appendValuePorts(graph, allocator, paths.allocator(), binding, ty, &next_region, &ports, &boundary, .input);
            }

            const Uses = struct {
                address: enum { none, read, write } = .none,
                field_address: bool = false,
                shared: bool = false,
                positions: std.ArrayList(PositionDemand) = .empty,
                moved: bool = false,
                assigned: bool = false,

                fn mutated(usage: @This()) bool {
                    return usage.moved or usage.assigned;
                }

                fn stable(usage: @This()) bool {
                    return usage.address == .none and !usage.field_address and !usage.mutated();
                }
            };
            var uses: std.AutoHashMapUnmanaged(Graph.GlobalBindingId, Uses) = .empty;
            defer uses.deinit(allocator);
            var boundary_nodes = body_nodes.keyIterator();
            while (boundary_nodes.next()) |site| {
                const node = graph.node(site.*).content;
                if (node != .function_call or node.function_call.callee_value != null) continue;
                const call = node.function_call;
                const callee = graph.function(call.callee);
                const transfer = @import("../primitives/registry.zig").forPrimitive(callee.safety_primitive);
                const demand = transfer.requires_storage_input orelse transfer.consumes_storage_input;
                if (demand == null and !callee.safety_primitive.checksBody() and !callee.safety_primitive.isExecutionLoan()) continue;
                const arguments = selectedCallArguments(graph, call.input, callee.input) catch continue;
                var path: std.ArrayList(Projection) = .empty;
                defer path.deinit(allocator);
                var publication: ?*const FunctionEffects = null;
                for (arguments, 0..) |argument, index| {
                    // An address created to implement an assignment does
                    // not itself expose a place across a call boundary.
                    const actual = graph.node(argument.value).content;
                    if (actual == .address_of and graph.node(actual.address_of).content == .struct_field_access) {
                        path.clearRetainingCapacity();
                        if (try structuralPlace(graph, allocator, actual.address_of, &.{}, &path)) |root| {
                            if (std.mem.indexOfScalar(Graph.GlobalBindingId, results, root) != null) {
                                const use = try uses.getOrPutValue(allocator, root, .{});
                                const scratch = edge_arena.allocator();
                                try use.value_ptr.positions.append(scratch, .{ .path = try scratch.dupe(Projection, path.items), .address = true });
                            }
                        }
                    }
                    if (demand != null and demand.? != index) continue;
                    const ty = graph.node(argument.value).ty orelse continue;
                    // Only bare addresses need acquisition demand propagated
                    // backwards. Aggregates already carry their typed receipts.
                    if (actual == .address_of or !@import("../global/types.zig").isBuiltin(graph, ty, .UIntNative)) continue;
                    path.clearRetainingCapacity();
                    const binding = (try structuralPlace(graph, allocator, argument.value, &.{}, &path)) orelse continue;
                    if (path.items.len != 0 or std.mem.indexOfScalar(Graph.GlobalBindingId, input, binding) == null) continue;
                    if (demand == null) {
                        if (publication == null) publication = try self.discoverFlow(call.callee) orelse break;
                        for (publication.?.inputs) |formal| {
                            if (formal.property.kind == .acquisition_receipt and std.mem.eql(u8, graph.text(graph.binding(formal.binding).name), graph.text(argument.name))) break;
                        } else continue;
                    }
                    try appendReceiptPort(.acquisition_receipt, allocator, binding, &.{}, &next_region, &ports, &boundary);
                }
            }
            next_region = @max(next_region, graph.bindings.items.len);
            const result_start = ports.items.len;
            var locals: std.AutoHashMapUnmanaged(Graph.GlobalBindingId, u32) = .empty;
            defer locals.deinit(allocator);
            var value_ports: std.ArrayList(Port) = .empty;
            defer value_ports.deinit(allocator);
            for (results) |result| {
                const start = ports.items.len;
                try locals.put(allocator, result, @intCast(start));
                const ty = graph.binding(result).ty;
                if (value_shape.transport(graph, ty).carriesState()) {
                    try appendValuePorts(graph, allocator, paths.allocator(), result, ty, &next_region, &ports, &value_ports, .result);
                } else {
                    const property: Property = .{ .region = @intFromEnum(result), .kind = .local_control };
                    try ports.append(allocator, property);
                    try value_ports.append(allocator, .{ .binding = result, .property = property });
                }
            }
            var snapshots: Snapshots = .{ .arena = edge_arena.allocator() };
            defer snapshots.deinit(allocator);
            var pending_shares: std.AutoHashMapUnmanaged(Site, void) = .empty;
            defer pending_shares.deinit(allocator);
            var node_keys = body_nodes.keyIterator();
            while (node_keys.next()) |site| {
                const node = graph.node(site.*).content;
                // A sealed carrier has one logical leaf even when its native
                // representation has several fields. There is no independent
                // permission to replace, move or borrow part of that leaf.
                if (editsSealedValue(graph, node)) {
                    self.failure = .{ .function = function, .site = site.* };
                    return error.PartialWitnessUpdate;
                }
                const target = switch (node) {
                    .address_of, .move_value => |operand| operand,
                    .assignment => |assignment| {
                        const entry = try uses.getOrPutValue(allocator, assignment.binding, .{});
                        if (!entry.value_ptr.assigned and graph.binding(assignment.binding).mutability == .constant)
                            try ports.append(allocator, try initializationGrant(assignment.binding));
                        entry.value_ptr.assigned = true;
                        continue;
                    },
                    else => continue,
                };
                // Sharing is an effect at address formation, even if the
                // resulting handle is unused. Never lower an unrepresented
                // transition as a plain borrow.
                if (isShare(graph, site.*)) {
                    const scratch = edge_arena.allocator();
                    var path: std.ArrayList(Projection) = .empty;
                    const binding = try structuralPlace(graph, scratch, target, &.{}, &path) orelse return error.UnsupportedSharing;
                    if (!value_shape.isPlainValue(graph, graph.binding(binding).ty)) return error.UnsupportedSharing;
                    for (path.items) |step| if (step != .field) return error.UnsupportedSharing;
                    try pending_shares.put(allocator, site.*, {});
                    const demand = try uses.getOrPutValue(allocator, binding, .{});
                    if (path.items.len == 0) demand.value_ptr.shared = true else try demand.value_ptr.positions.append(scratch, .{ .path = path.items, .address = true });
                }
                const base = try peelFields(graph, target, null);
                const place = graph.node(base).content;
                if (place != .binding_use) continue;
                const entry = try uses.getOrPutValue(allocator, place.binding_use, .{});
                const use = entry.value_ptr;
                if (node == .move_value) {
                    use.moved = true;
                    const ty = graph.binding(place.binding_use).ty;
                    // A by-value parameter and a local use the same positions.
                    // Consuming a record vacates its slot, never its referents.
                    if ((target != base and value_shape.isPlainValue(graph, ty)) or
                        (value_shape.describe(graph, ty) == .record and value_shape.transport(graph, ty).copiesObservations()))
                    {
                        const scratch = edge_arena.allocator();
                        var path: std.ArrayList(Projection) = .empty;
                        _ = try peelFields(graph, target, .{ .allocator = scratch, .reverse = &path });
                        std.mem.reverse(Projection, path.items);
                        try use.positions.append(scratch, .{ .path = path.items });
                    }
                } else if (target != base) {
                    use.field_address = true;
                } else if (use.address != .write) {
                    const pointer = if (graph.node(site.*).ty) |id| graph.resolvedSemanticType(id) else null;
                    use.address = if (pointer != null and pointer.? == .pointer and pointer.?.pointer.mutability == .read_only) .read else .write;
                }
            }
            const result_count = value_ports.items.len;
            // A native call can issue into a local declared before a branch.
            // Outside that address slot only typed receipts carry its grant.
            var acquisitions: std.AutoHashMapUnmanaged(Graph.GlobalBindingId, Acquisition) = .empty;
            defer acquisitions.deinit(allocator);
            for (flow.blocks) |block| {
                const write = block.bindingWrite(graph) orelse continue;
                const binding = write.binding;
                const producer = nativeAcquisition(graph, write.value) orelse continue;
                const entry = try acquisitions.getOrPut(allocator, binding);
                if (entry.found_existing) {
                    if (entry.value_ptr.failure != producer.failure) return error.UnsupportedAcquisition;
                    continue;
                }
                // A native producer seeds the same structural worklist as a
                // returned capability. Only the outcome belongs to the producer.
                if (std.mem.indexOfScalar(Graph.GlobalBindingId, results, binding) != null or
                    std.mem.indexOfScalar(Graph.GlobalBindingId, input, binding) != null or
                    (uses.get(binding) orelse Uses{}).address != .none) return error.UnsupportedAcquisition;
                try appendReceiptPort(.acquisition_receipt, allocator, binding, &.{}, &next_region, &ports, &value_ports);
                const receipt = (findValuePort(value_ports.items, binding, &.{}, .acquisition_receipt) orelse return error.InvalidInterface).property;
                entry.value_ptr.* = .{
                    .outcome = .{ .region = receipt.region, .kind = .local_control },
                    .receipt = receipt,
                    .failure = producer.failure,
                };
            }
            const backing_start = ports.items.len;
            // Instantiate each exported storage identity once per site. The
            // first is indexed by the site itself. Further identities occupy
            // the same fresh namespace as individually exposed result slots.
            var staging: ?u32 = null;
            var storage_sites = body_nodes.keyIterator();
            while (storage_sites.next()) |site| {
                const target_fn = try self.discoverTarget(site.*) orelse continue;
                const function_info = graph.function(target_fn);
                if (function_info.safety_primitive != .establish_storage) {
                    if (function_info.safety_primitive != .none) continue;
                    const returns_owner = for (graph.binding_refs.items[function_info.output_bindings.start..][0..function_info.output_bindings.len]) |result| {
                        if (value_shape.transport(graph, graph.binding(result).ty).movesOwner()) break true;
                    } else false;
                    if (!returns_owner) {
                        for (graph.binding_refs.items[function_info.input_bindings.start..][0..function_info.input_bindings.len]) |parameter| {
                            const shape = value_shape.describe(graph, graph.binding(parameter).ty);
                            if (shape == .reference and shape.reference.mutability == .read_write and value_shape.transport(graph, shape.reference.child).movesOwner()) break;
                        } else continue;
                    }
                    const callee = try self.discoverFlow(target_fn) orelse continue;
                    var first = true;
                    for (callee.outputs) |output| {
                        if (output.property.kind != .acquisition_origin) continue;
                        if (std.mem.indexOfScalar(Graph.GlobalBindingId, callee.results, output.binding) == null)
                            staging = Property.lexicalRegion(std.math.cast(u31, graph.bindings.items.len + graph.nodes.items.len) orelse return error.GraphTooLarge);
                        if (first) {
                            first = false;
                            try appendStoragePorts(allocator, &ports, try privateBacking(graph, site.*), .acquired);
                        } else {
                            try appendStoragePorts(allocator, &ports, Property.lexicalRegion(std.math.cast(u31, next_private) orelse return error.GraphTooLarge), .acquired);
                            next_private += 1;
                        }
                    }
                    continue;
                }
                const region = try privateBacking(graph, site.*);
                try appendStoragePorts(allocator, &ports, region, .acquired);
            }
            if (staging) |region| try appendStoragePorts(allocator, &ports, region, .acquired);

            const backing_end = ports.items.len;
            // A by-value parameter starts in an initialized local slot.
            // Materialize it only when its occupancy can change.
            for (input) |binding| {
                const use = uses.get(binding) orelse continue;
                if (!use.mutated() or locals.contains(binding)) continue;
                const ty = graph.binding(binding).ty;
                if (valueFact(graph, ty) != .initialization) continue;
                if (use.address != .none) return error.UnsupportedBody;
                try locals.put(allocator, binding, @intCast(ports.items.len));
                try ports.append(allocator, .{ .region = @intFromEnum(binding), .kind = .local_control });
            }
            // Taking the address of a by-value handle exposes the local
            // argument slot. Its contents retain the caller's observation.
            for (input) |binding| {
                if ((uses.get(binding) orelse Uses{}).address == .none or value_shape.describe(graph, graph.binding(binding).ty) != .virtual) continue;
                const region = Property.lexicalRegion(std.math.cast(u31, @intFromEnum(binding)) orelse return error.GraphTooLarge);
                try snapshots.coordinates.put(allocator, binding, .{ .region = region });
                try appendStoragePorts(allocator, &ports, region, .lexical);
                try ports.append(allocator, .{ .region = region, .kind = .reference_origin });
            }

            var producers = acquisitions.valueIterator();
            while (producers.next()) |producer| try ports.append(allocator, producer.outcome);
            for (flow.blocks) |block| {
                const capture: ?Snapshots.Use = switch (block.action) {
                    .produce => |value| .{ .consumer = value.consumer, .expression = value.expression },
                    .choice_value => |expression| .{ .consumer = null, .expression = expression },
                    .condition => |condition| .{ .consumer = null, .expression = condition.expression },
                    else => null,
                };
                if (capture) |use| capture_result: {
                    const ty = graph.node(use.expression).ty orelse break :capture_result;
                    const selected = callProjection(graph, use.expression);
                    const node = graph.node(selected.site).content;
                    if (use.consumer == null) {
                        if (node != .function_call and node != .virtual_call) break :capture_result;
                        if (block.action == .choice_value) {
                            if (variantCount(graph, ty) == 0) break :capture_result;
                        } else if (valueFact(graph, ty) != .boolean) break :capture_result;
                    }
                    if (snapshots.values.contains(use)) {
                        if (use.consumer != null) return error.UnsupportedBody;
                        break :capture_result;
                    }
                    const start = ports.items.len;
                    var leaves: std.ArrayList(OperandPort) = .empty;
                    defer leaves.deinit(allocator);
                    if (value_shape.transport(graph, ty).carriesState()) {
                        try appendValuePorts(graph, allocator, edge_arena.allocator(), use.expression, ty, &next_region, &ports, &leaves, .result);
                    } else {
                        const region = std.math.cast(u30, next_region) orelse return error.GraphTooLarge;
                        next_region += 1;
                        try ports.append(allocator, .{ .region = region, .kind = .local_control });
                    }
                    if (start == ports.items.len) break :capture_result;
                    try snapshots.values.put(allocator, use, .{ .coordinate = @intCast(start), .property = ports.items[start], .layout = try edge_arena.allocator().dupe(OperandPort, leaves.items) });
                }
                if (block.action == .select_variant) {
                    const arm = block.action.select_variant;
                    const source = graph.node(arm.expression).content;
                    if (source == .binding_use and arm.payload_mode == .move and
                        valueFact(graph, graph.binding(source.binding_use).ty) == .choice_tag)
                    {
                        const demand = try uses.getOrPutValue(allocator, source.binding_use, .{});
                        try demand.value_ptr.positions.append(edge_arena.allocator(), .{ .path = &.{} });
                    }
                    if (arm.payload_binding) |binding| {
                        const ty = graph.binding(binding).ty;
                        if ((arm.payload_mode == .value or arm.payload_mode == .move) and !locals.contains(binding)) {
                            const payload_transport = value_shape.transport(graph, ty);
                            if (payload_transport.copiesObservations() or (arm.payload_mode == .move and payload_transport.movesOwner())) {
                                try locals.put(allocator, binding, @intCast(ports.items.len));
                                try appendValuePorts(graph, allocator, snapshots.arena, binding, ty, &next_region, &ports, &value_ports, .local);
                            } else if (valueFact(graph, ty) == .initialization) {
                                try locals.put(allocator, binding, @intCast(ports.items.len));
                                try ports.append(allocator, .{ .region = @intFromEnum(binding), .kind = .local_control });
                            }
                        }
                    }
                }
                if (block.action != .statement) continue;
                const node = graph.node(block.action.statement).content;
                if (node != .binding_declaration) continue;
                const binding = graph.binding(node.binding_declaration);
                if (@intFromEnum(binding.ty) >= graph.types.items.len) return error.UnsupportedBody;
                const use = uses.get(node.binding_declaration) orelse Uses{};
                if (ingress == node.binding_declaration) {
                    if (!use.stable()) return error.UnsupportedExecution;
                    continue;
                }
                const shape = value_shape.describe(graph, binding.ty);
                const binding_transport = value_shape.transport(graph, binding.ty);
                const borrowed_record = binding_transport.copiesObservations() and shape == .record;
                const addressed_handle = shape == .virtual and !use.mutated();
                if (use.address != .none and
                    (valueFact(graph, binding.ty) == .initialization or borrowed_record or addressed_handle))
                {
                    const local = node.binding_declaration;
                    if (!locals.contains(local)) {
                        const region = Property.lexicalRegion(std.math.cast(u31, @intFromEnum(local)) orelse return error.GraphTooLarge);
                        try locals.put(allocator, local, @intCast(ports.items.len));
                        const slot = try snapshots.coordinates.getOrPutValue(allocator, local, .{ .region = region });
                        slot.value_ptr.region = region;
                        slot.value_ptr.shareable = use.shared;
                        try appendStoragePorts(allocator, &ports, region, .lexical);
                        if (use.shared) try ports.append(allocator, .{ .region = region, .kind = .shared });
                        try ports.append(allocator, .{ .region = region, .kind = .reference_origin });
                        if (borrowed_record or addressed_handle) {
                            if (binding.deferred_initialization or binding.initialization == null) return error.UnsupportedBody;
                            try appendValuePorts(graph, allocator, snapshots.arena, local, binding.ty, &next_region, &ports, &value_ports, .local);
                        }
                    }
                    continue;
                }
                const initializer = if (block.bindingWrite(graph)) |write| write.value else null;
                if (!binding.deferred_initialization and binding_transport.carriesState()) {
                    if (locals.contains(node.binding_declaration)) continue;
                    const local = node.binding_declaration;
                    try locals.put(allocator, local, @intCast(ports.items.len));
                    const start = value_ports.items.len;
                    try appendValuePorts(graph, allocator, snapshots.arena, local, binding.ty, &next_region, &ports, &value_ports, .local);
                    // A stored observation is always the value of its port.
                    // A stable address may additionally name a typed place
                    // for operations on its contents, such as child cleanup.
                    if (shape == .reference and (binding.mutability == .constant or use.stable()) and initializer != null) {
                        try snapshots.coordinates.put(allocator, local, .{ .region = value_ports.items[start].property.region });
                    }
                    continue;
                }
                const kind = valueFact(graph, binding.ty) orelse continue;
                if (binding.deferred_initialization and !acquisitions.contains(node.binding_declaration)) continue;
                if (binding.initialization == null and kind != .initialization) continue;
                if (kind == .boolean and binding.mutability == .constant) {
                    const value = graph.node(initializer.?).content;
                    if (value == .bool_literal) continue;
                }
                const property: Property = .{ .region = @intFromEnum(node.binding_declaration), .kind = .local_control };
                if (locals.contains(node.binding_declaration)) continue;
                try locals.put(allocator, node.binding_declaration, @intCast(ports.items.len));
                try ports.append(allocator, property);
            }

            const place_start = value_ports.items.len;
            for (results) |result| {
                const use = uses.get(result) orelse Uses{};
                const ty = graph.binding(result).ty;
                if (!value_shape.supportsRecordStore(graph, ty)) continue;
                try value_shape.walk(graph, ty, allocator, PlaceLayout{
                    .graph = graph,
                    .allocator = allocator,
                    .paths = edge_arena.allocator(),
                    .binding = result,
                    .demands = use.positions.items,
                    .base = next_private,
                    .start = place_start,
                    .ports = &ports,
                    .values = &value_ports,
                });
            }
            const local_start = value_ports.items.len;
            var demands = uses.iterator();
            while (demands.next()) |entry| {
                const binding = entry.key_ptr.*;
                const use = entry.value_ptr.*;
                if (use.positions.items.len == 0 or std.mem.indexOfScalar(Graph.GlobalBindingId, results, binding) != null) continue;
                const decl = graph.binding(binding);
                const exposed = for (use.positions.items) |position| {
                    if (position.address) break true;
                } else false;
                const parameter = std.mem.indexOfScalar(Graph.GlobalBindingId, input, binding) != null;
                if (exposed and (use.mutated() or parameter)) return error.UnsupportedSharing;
                if (use.address != .none or
                    (!parameter and (decl.deferred_initialization or decl.initialization == null or !locals.contains(binding))))
                    return error.UnsupportedProjection;
                try value_shape.walk(graph, decl.ty, allocator, PlaceLayout{
                    .graph = graph,
                    .allocator = allocator,
                    .paths = edge_arena.allocator(),
                    .binding = binding,
                    .demands = use.positions.items,
                    .base = next_private,
                    .start = place_start,
                    .ports = &ports,
                    .values = &value_ports,
                    .local = true,
                });
            }
            const result_places = value_ports.items[place_start..local_start];
            const local_places = value_ports.items[local_start..];
            const write_places = PlaceWrites{ .positions = value_ports.items[place_start..], .anchors = anchors.items };
            snapshots.local_places = local_places;
            snapshots.aggregate_ports = value_ports.items;
            // A slot version can restrict a view but is never itself an
            // address, grant, or owner. Its enclosing storage bounds its life.
            for (anchors.items) |slot| {
                const use = uses.get(slot.binding) orelse return error.UnsupportedProjection;
                if (use.address != .read or use.moved or lexicalBindingRegion(&snapshots, slot.binding) == null)
                    return error.UnsupportedProjection;
                try ports.append(allocator, slot.property);
                try ports.append(allocator, .{ .region = slot.property.region, .kind = .backing_valid });
            }
            // Destruction and replacement still need an exact disposition.
            // These paths are local to lowering. A copy always reads its
            // own reaching observation, including its grant and version.
            var copies: std.ArrayList(*Snapshots.Slot) = .empty;
            defer copies.deinit(allocator);
            var slots = snapshots.coordinates.iterator();
            while (slots.next()) |entry| {
                const local = entry.key_ptr.*;
                const slot = entry.value_ptr;
                if (Property.isLexicalRegion(slot.region) or value_shape.describe(graph, graph.binding(local).ty) != .reference) continue;
                var origin = slot;
                var binding = local;
                while (origin.selection == null) {
                    const value = graph.binding(binding).initialization orelse break;
                    if (graph.node(value).content == .address_of) {
                        var reverse: std.ArrayList(Projection) = .empty;
                        defer reverse.deinit(allocator);
                        const selection = try snapshots.arena.create(Snapshots.Selection);
                        selection.* = try addressSelection(graph, &snapshots, value, .{ .allocator = allocator, .reverse = &reverse }) orelse break;
                        selection.reverse = try snapshots.arena.dupe(Projection, selection.reverse);
                        origin.selection = selection;
                        break;
                    }
                    binding = referenceCopyBinding(graph, value) orelse forwardedBinding(graph, value) catch break;
                    // Formal referents already have a place in the function
                    // interface. Preserve that path for projected custody checks.
                    if (findValuePort(boundary.items, binding, &.{}, .generation)) |_| {
                        const selection = try snapshots.arena.create(Snapshots.Selection);
                        selection.* = .{
                            .base = value,
                            .reverse = &.{},
                            .source = storedReference(boundary.items, &snapshots, binding, &.{}),
                        };
                        origin.selection = selection;
                        break;
                    }
                    const source = snapshots.coordinates.getPtr(binding) orelse break;
                    if (Property.isLexicalRegion(source.region)) break;
                    if (copies.items.len >= snapshots.coordinates.count()) return error.InvalidInterface;
                    try copies.append(allocator, origin);
                    origin = source;
                }
                while (copies.pop()) |copy| copy.selection = origin.selection;
            }
            slots = snapshots.coordinates.iterator();
            while (slots.next()) |entry| {
                const slot = entry.value_ptr;
                const selection = slot.selection orelse continue;
                if (selection.source == null) {
                    selection.source = resolveReference(graph, allocator, boundary.items, &snapshots, selection.base, &.{}) catch |err| switch (err) {
                        error.UnsupportedBody => continue,
                        else => return err,
                    };
                    selection.resolveOwner(boundary.items);
                }
            }

            for ([_][]const Port{ boundary.items, value_ports.items }) |layout| {
                for (layout) |leaf| {
                    if (leaf.property.kind != .value_custody or leaf.projections.len == 0 or leaf.projections[0] == .dereference) continue;
                    try ports.append(allocator, fieldVersion(leaf.property.region));
                }
            }
            var field_receiver: ?u32 = null;
            // The value layout determines the place, independently of
            // whether the flow contains a reachable cleanup statement.
            for (value_ports.items[0..place_start]) |leaf| {
                if (leaf.property.kind != .occupancy) continue;
                for ([_]Property.Kind{ .generation, .authority, .read_authority, .backing_valid }) |kind|
                    try ports.append(allocator, .{ .region = leaf.property.region, .kind = kind });
            }
            for (boundary.items) |formal| {
                if (formal.property.kind != .value_occupied or formal.projections.len != 0) continue;
                try appendStoragePorts(allocator, &ports, try lexicalOwner(formal.binding), .lexical);
            }
            for (flow.blocks) |block| {
                if (block.action == .destination and block.action.destination.phase == .capture) {
                    const write = block.action.destination.write;
                    if (Flow.Block.selectedBinding(graph, write) != null)
                        try ports.append(allocator, try capturedGeneration(graph, write));
                }
                if (block.action != .statement) continue;
                // Boundary discovery must not reject an unreachable call.
                if (field_receiver != null) continue;
                const cleanup = (cleanupAt(graph, block.action.statement) catch continue) orelse continue;
                if (cleanup.target == .explicit or block.cleanup == .field) {
                    // A consumed child needs a receiver distinct from its live parent.
                    field_receiver = Property.lexicalRegion(std.math.cast(u31, graph.bindings.items.len + graph.nodes.items.len + 1) orelse return error.GraphTooLarge);
                    try appendStoragePorts(allocator, &ports, field_receiver.?, .lexical);
                }
            }

            const Row = struct {
                transitions: std.ArrayList(Transition) = .empty,
            };
            const rows = try allocator.alloc(Row, flow.blocks.len);
            @memset(rows, .{});
            defer {
                for (rows) |*row| {
                    for (row.transitions.items) |*transition| if (transition.effect) |*effect| effect.deinit(allocator);
                    row.transitions.deinit(allocator);
                }
                allocator.free(rows);
            }
            // The caller validates the acquisition and its parent at every
            // observed raw input. Copies retain that input's storage identity.
            for (boundary.items) |port| {
                if (port.property.kind == .generation and try isAddressPort(graph, port))
                    try snapshots.checked_inputs.append(allocator, port.property.region);
            }
            var edges: std.ArrayList([]const EffectSummary.FlowEdge) = .empty;
            defer edges.deinit(allocator);
            try edges.appendNTimes(allocator, &.{}, flow.blocks.len + 1);
            var sites: Sites = .empty;
            defer sites.deinit(allocator);
            var evaluate: Evaluation = .{
                .allocator = allocator,
                .graph = graph,
                .inputs = input,
                .boundary = boundary.items,
                .snapshots = &snapshots,
                .locals = &locals,
                .ports = ports.items,
                .sites = &sites,
            };
            // Hidden arguments are materialized by the same operand resolution
            // as ordinary reads. Neither a scan of callers nor a scan of cleanup
            // sites can tell us which domains those operations actually select.
            const domain_start = ports.items.len;
            var domains: DomainLayout = .{
                .ev = &evaluate,
                .ports = &ports,
                .next = &next_region,
                .paths = paths.allocator(),
            };
            var seen = try std.DynamicBitSetUnmanaged.initEmpty(allocator, flow.blocks.len);
            defer seen.deinit(allocator);
            var pending: std.ArrayList(usize) = .empty;
            defer pending.deinit(allocator);
            try pending.append(allocator, flow.entry);
            while (pending.pop()) |index| {
                if (seen.isSet(index)) continue;
                seen.set(index);
                const block = flow.blocks[index];
                snapshots.consumer = if (block.action == .select_variant) null else index;
                const row = &rows[index];
                if (index == flow.return_exit) {
                    try row.transitions.append(allocator, .{ .target = flow.normal_exit });
                    continue;
                }
                var buffer: [2]Flow.Edge = undefined;
                const successors = flow.edges(index, &buffer);
                for (successors) |edge| {
                    const statement_site = if (block.action == .statement) block.action.statement else null;
                    errdefer if (self.failure == null) {
                        const site = switch (block.action) {
                            .destination => |access| access.write,
                            .statement, .initialize_once => |statement| statement,
                            .produce => |value| value.expression,
                            .condition => |condition| condition.expression,
                            .choice_value => |site| site,
                            .select_variant => |arm| arm.expression,
                            else => null,
                        };
                        self.failure = .{ .function = function, .site = site };
                    };
                    // A proved whole-place selection uses the ordinary
                    // cleanup and binding write. Only evaluating the address
                    // and freezing its generation are specific to borrowing.
                    if (block.action == .destination) {
                        const access = block.action.destination;
                        if (Flow.Block.selectedBinding(graph, access.write)) |binding| {
                            const pointer = graph.node(access.write).content.pointer_assignment.pointer;
                            const place = Place.indirect(graph, &snapshots, pointer) orelse return error.UnsupportedReplacement;
                            if (place.binding != binding) return error.UnsupportedReplacement;
                            const region = ownerRegion(boundary.items, value_ports.items, binding) orelse return error.UnsupportedReplacement;
                            if (!Property.isLexicalRegion(region)) return error.UnsupportedReplacement;
                            var operations: std.ArrayList(effect_instruction.Instruction) = .empty;
                            defer operations.deinit(allocator);
                            const frozen = try capturedGeneration(graph, access.write);
                            switch (access.phase) {
                                .capture => {
                                    const view = place.via orelse ReferenceOperand.current(region);
                                    try requireLiveObservation(allocator, view, access.write, &sites, &operations);
                                    try operations.append(allocator, .{ .operation = .{ .property = .{
                                        .target = frozen,
                                        .source = view.observation,
                                        .action = .copy,
                                    } } });
                                },
                                .validate => {
                                    try requireLiveObservation(allocator, .{ .region = region, .observation = frozen }, access.write, &sites, &operations);
                                    try operations.append(allocator, try placeGrant(allocator, &sites, access.write, region, .write));
                                },
                            }
                            try appendInstructions(allocator, edge_arena.allocator(), operations.items, edge.destination, &row.transitions);
                            continue;
                        }
                    }
                    const captured = if (block.action == .destination)
                        block.action.destination.write
                    else if (block.cleanup == .captured)
                        block.cleanup.captured
                    else if (block.operand == .replacement and block.bindingWrite(graph) == null)
                        statement_site
                    else
                        null;
                    if (captured) |write_site| {
                        const store = storeOperand(graph, write_site) orelse return error.UnsupportedReplacement;
                        if (store.target != .indirect or store.selection != null) return error.UnsupportedReplacement;
                        const pointer = graph.node(store.target.indirect).content;
                        if (pointer != .binding_use) return error.UnsupportedReplacement;
                        const slot = snapshots.coordinates.get(pointer.binding_use) orelse return error.UnsupportedReplacement;
                        const selection = slot.selection orelse return error.UnsupportedReplacement;
                        const owner = selection.owner orelse return error.UnsupportedReplacement;
                        if (owner.depth != selection.reverse.len) return error.UnsupportedReplacement;
                        const field = owner.region;
                        const custody = ownerPorts(field)[0];
                        var operations: std.ArrayList(effect_instruction.Instruction) = .empty;
                        defer operations.deinit(allocator);
                        if (block.cleanup == .captured) {
                            // Only a proved vacant place can omit old-value cleanup.
                            try requireCustody(allocator, slot, custody, false, write_site, DiagnosticSite.cleanup_retirement_step, &sites, &operations);
                        } else {
                            const parent = try slot.observed();
                            // Replacement requires live storage and a write
                            // grant even after the child has been vacated.
                            try requireObservationAccess(allocator, parent, write_site, .backing_write, &sites, &operations);
                            const container = selection.source orelse return error.UnsupportedReplacement;
                            if (container.originProperty() != null) return error.UnsupportedReplacement;
                            try appendAccessCheck(allocator, &sites, &operations, write_site, DiagnosticSite.write_occupancy_step, booleanCheck(container.region, .occupancy));
                            try checkSelection(allocator, slot, write_site, &sites, &operations);
                        }
                        if (block.operand == .replacement) {
                            const prepared = block.operand.replacement;
                            const place = try Place.moved(graph, &snapshots, prepared);
                            const source = try place.requireConsumption(allocator, graph, boundary.items, value_ports.items, prepared, .move, &sites, &operations);
                            const destination = for (boundary.items) |port| {
                                if (port.property.kind == .value_generation and port.property.region == field) break port;
                            } else return error.UnsupportedReplacement;
                            try operations.append(allocator, .{ .operation = .{ .access_observation = .{
                                .source = .stored(slot.region),
                                .use = .{ .commit = .{
                                    .source = source[0],
                                    .occupied = try recordDiagnostic(allocator, &sites, write_site, DiagnosticSite.cleanup_retirement_step),
                                    .empty_source = try recordDiagnostic(allocator, &sites, prepared, DiagnosticSite.move_occupancy_step),
                                } },
                            } } });
                            try transferEvaluated(allocator, place.contents(value_ports.items), Port.view(boundary.items, destination.binding, destination.projections), .{
                                .source = try recordDiagnostic(allocator, &sites, prepared, DiagnosticSite.move_occupancy_step),
                                .destination = try recordDiagnostic(allocator, &sites, write_site, DiagnosticSite.cleanup_retirement_step),
                            }, &operations);
                            try vacate(allocator, &operations, source[1]);
                            if (self.annotations) |annotations| try annotations.recordInitialization(allocator, write_site, true);
                        }
                        try appendInstructions(allocator, edge_arena.allocator(), operations.items, edge.destination, &row.transitions);
                        continue;
                    }
                    const write: ?ValueWrite = switch (block.action) {
                        .statement => try valueWrite(allocator, graph, block, &locals, ports.items, value_ports.items),
                        .produce => |value| try captureWrite(graph, &snapshots, value.consumer, value.expression) orelse return error.UnsupportedBody,
                        .choice_value => |expression| try captureWrite(graph, &snapshots, null, expression),
                        .condition => |condition| try captureWrite(graph, &snapshots, null, condition.expression),
                        else => null,
                    };
                    const destruction = if (statement_site) |site| try cleanupAt(graph, site) else null;
                    const evaluated_site = if (destruction == null) statement_site else null;
                    if (if (write) |update| update.operand else evaluated_site) |site| {
                        const projection: CallProjection = if (write != null) callProjection(graph, site) else .{ .site = site, .index = 0 };
                        const call_site = projection.site;
                        const result_index = projection.index;
                        if (write) |update| if (update.binding) |binding| {
                            if (acquisitions.get(binding)) |acquisition| {
                                const producer = nativeAcquisition(graph, site);
                                var operations: std.ArrayList(effect_instruction.Instruction) = .empty;
                                defer operations.deinit(allocator);
                                if (producer) |native| {
                                    const callee = graph.function(native.call.callee);
                                    const arguments = try selectedCallArguments(graph, native.call.input, callee.input);
                                    // The registered acquisition primitives take
                                    // scalar extents and an FFI reference. Check
                                    // the grant before either receipt outcome.
                                    for (arguments) |argument| {
                                        const ty = graph.node(argument.value).ty orelse return error.UnsupportedAcquisition;
                                        if (value_shape.describe(graph, ty) != .reference) {
                                            try evaluate.readArgument(argument.value, &operations);
                                            continue;
                                        }
                                        const grant = try resolveReadReference(graph, allocator, boundary.items, &snapshots, argument.value, &sites, &operations);
                                        if (grant.originProperty() != null or grant.observation.kind != .generation_snapshot) return error.UnsupportedAcquisition;
                                        try requireCapability(allocator, grant.region, &sites, &operations);
                                    }
                                } else {
                                    const value = graph.node(site).content;
                                    if (value != .int_literal or value.int_literal != acquisition.failure.sentinel(graph.target.stdTarget()))
                                        return error.UnsupportedAcquisition;
                                }
                                const diagnostic = try recordDiagnostic(allocator, &sites, call_site, DiagnosticSite.receipt_vacancy_step);
                                const prefix_len = operations.items.len;
                                for ([_]bool{ false, true }) |success| {
                                    if (success and producer == null) break;
                                    operations.shrinkRetainingCapacity(prefix_len);
                                    try operations.appendSlice(allocator, &try effect_instruction.Instruction.acquisition(acquisition.outcome, acquisition.receipt, diagnostic, success));
                                    try operations.append(allocator, booleanWrite(ports.items[update.target], true));
                                    try appendInstructions(allocator, edge_arena.allocator(), operations.items, edge.destination, &row.transitions);
                                }
                                continue;
                            }
                        };
                        if (try self.resolveCall(call_site, boundary.items, &snapshots)) |invocation| {
                            const method = if (invocation.capture) |capture| graph.virtual_registries.items[@intFromEnum(capture.call.safety_methods)] else null;
                            var declared = if (method != null and method.?.effect_inputs.len != 0) try self.declaredFlow(method.?) else null;
                            defer if (declared) |*owned| owned.deinit(allocator);
                            const publication = if (invocation.callee) |id| try self.inferFlow(id) else if (declared) |*effect| effect else null;
                            const access_from_signature = if (invocation.capture) |capture|
                                invocation.callee == null and capture.contract.relocations.len == 0
                            else
                                false;
                            if (publication) |summary| if (summary.worker != null) return error.UnsupportedExecution;
                            const arguments = try selectedCallArguments(graph, invocation.input, invocation.parameters);
                            var reads: std.ArrayList(effect_instruction.Instruction) = .empty;
                            defer reads.deinit(allocator);
                            const frame = try edge_arena.allocator().create(CallFrame);
                            frame.* = .{ .graph = graph, .layout = value_ports.items };
                            const owners = &frame.owners;
                            var close_borrows: std.ArrayList(effect_instruction.Instruction) = .empty;
                            defer close_borrows.deinit(allocator);
                            // Dispatch selects an effect. It never changes evaluation
                            // of the handle, its captured lifetime or the arguments.
                            if (invocation.capture) |capture| {
                                const dispatch = capture.call;
                                try readHandle(allocator, graph, boundary.items, &snapshots, dispatch.handle, capture.reference, call_site, &sites, &reads);
                                if (access_from_signature and !capture.contract.bounded_access)
                                    try requireObservationAccess(allocator, capture.reference, call_site, .{ .value = dispatch.self_permission == .read_write }, &sites, &reads);
                            }
                            for (arguments, 0..) |argument, argument_index| {
                                if (invocation.capture) |capture| {
                                    if (argument_index == capture.call.self_input_index) continue;
                                    if (publication == null and capture.contract.transfers.len != 0 and
                                        argument_index == capture.contract.transfers[0].input_index) continue;
                                    const ty = graph.fields.items[invocation.parameters.start + argument_index].ty;
                                    const value = value_shape.Value.fromType(graph, ty);
                                    if (value.carries_address) {
                                        if (publication == null and write != null) return error.UnsupportedVirtual;
                                        try requireAddressUse(allocator, graph, boundary.items, &snapshots, argument.value, &sites, &reads);
                                        continue;
                                    }
                                    if (access_from_signature) {
                                        if (!capture.contract.bounded_access and value.shape == .reference) {
                                            const permission = value.shape.reference.mutability;
                                            try requireStorageAccess(allocator, graph, boundary.items, &snapshots, argument.value, call_site, if (permission == .read_write) .write else .read, &sites, &reads);
                                        } else try evaluate.readArgument(argument.value, &reads);
                                        continue;
                                    }
                                }
                                const borrowed_place = try ownerBorrow(graph, &snapshots, boundary.items, argument.value);
                                if (borrowed_place == null and snapshots.evaluated(argument.value) != null) continue;
                                errdefer if (self.failure == null) {
                                    self.failure = .{ .function = function, .site = argument.value };
                                };
                                const operand = graph.node(argument.value);
                                // Passing a reference loads the handle. Only the
                                // callee's accesses require the referent's contents.
                                if (operand.content == .binding_use and value_shape.describe(graph, graph.binding(operand.content.binding_use).ty) != .reference)
                                    try requireIntact(.value, allocator, graph, boundary.items, null, operand.content.binding_use, &.{}, argument.value, DiagnosticSite.read_occupancy_step, &sites, &reads);
                                // Only an access-only summary may use the enclosing
                                // footprint in place of a projected storage identity.
                                if (operand.content == .address_of and graph.node(operand.content.address_of).content == .struct_field_access) {
                                    const pointer = value_shape.describe(graph, operand.ty orelse return error.UnsupportedBody);
                                    if (pointer != .reference) return error.UnsupportedBody;
                                    if (try projectedPlace(graph, allocator, &snapshots, operand.content.address_of)) |position| {
                                        try requireObservationAccess(allocator, position, argument.value, .address, &sites, &reads);
                                        continue;
                                    }
                                    const base = try borrowFootprint(graph, argument.value, pointer.reference.mutability);
                                    if (base == argument.value or !try publication.?.permitsEnclosingFootprint(allocator, graph, argument.name)) return error.UnsupportedBody;
                                    // A mutable borrow checks authority without
                                    // overwriting the field's linear contents.
                                    try requireStorageAccess(allocator, graph, boundary.items, &snapshots, base, operand.content.address_of, if (pointer.reference.mutability == .read_write) .borrow_mut else .read, &sites, &reads);
                                    continue;
                                }
                                if (borrowed_place) |borrow| {
                                    const shape = value_shape.describe(graph, operand.ty orelse return error.UnsupportedBody);
                                    if (shape != .reference) return error.UnsupportedBody;
                                    const owner_binding: Graph.GlobalBindingId = @enumFromInt(Property.lexicalOrdinal(borrow.region));
                                    const owner = ownerRegion(boundary.items, value_ports.items, owner_binding) orelse return error.InvalidInterface;
                                    if (borrow.region != owner) try requireOwner(allocator, graph, boundary.items, value_ports.items, owner_binding, owner, &.{}, argument.value, .read, &sites, &reads);
                                    if (borrow.region == owner) {
                                        if (borrow.observation.kind == .generation_snapshot)
                                            try requireLiveObservation(allocator, borrow, argument.value, &sites, &reads);
                                        const slot = try owners.getOrPut(edge_arena.allocator(), .{ .region = owner, .kind = .custody });
                                        const writable = shape.reference.mutability == .read_write;
                                        // Custody is accounted for once per place. Each
                                        // formal retains its own access restriction.
                                        if (slot.found_existing) {
                                            slot.value_ptr.writable = slot.value_ptr.writable or writable;
                                        } else slot.value_ptr.* = .{
                                            .source = .{ .place = Port.view(value_ports.items, owner_binding, &.{}) },
                                            .writable = writable,
                                        };
                                        continue;
                                    }
                                    // Materialize the whole slot for the duration of this call.
                                    // Stored references retain their own generations beyond it.
                                    try reads.appendSlice(allocator, &startLexicalStorage(borrow.region, true));
                                    try reads.append(allocator, booleanWrite(.{ .region = borrow.region, .kind = .occupancy }, true));
                                    try close_borrows.append(allocator, .{
                                        .operation = .{ .end_storage_lifetime = .{ .region = borrow.region, .cause = .scope } },
                                        .diagnostic = try recordDiagnostic(allocator, &sites, argument.value, DiagnosticSite.execution_expiry_step),
                                    });
                                    continue;
                                }
                                try evaluate.readArgument(argument.value, &reads);
                            }
                            if (invocation.capture) |capture|
                                try requireDeclaredAccess(allocator, graph, boundary.items, &snapshots, capture.call, capture.contract, arguments, capture.reference, call_site, &sites, &reads);

                            const callee = publication orelse {
                                const capture = invocation.capture.?;
                                if (write) |update| {
                                    if (result_index != 0 or update.field != null) return error.UnsupportedVirtual;
                                    if (capture.rule) |rule| switch (rule) {
                                        .forward => |ordinal| try evaluate.route(update, arguments[ordinal].value, &reads, &reads),
                                        .construct => |shape| {
                                            if (update.kind != .owner) return error.UnsupportedVirtual;
                                            const prefix = reads.items.len;
                                            for (0..shape.alternatives) |tag| {
                                                reads.shrinkRetainingCapacity(prefix);
                                                if (update.layout) |layout| {
                                                    try evaluate.construct(OperandPort.view(layout, update.operand, &.{}), shape, @intCast(tag), capture.contract, call_site, &reads);
                                                } else {
                                                    try evaluate.construct(Port.view(value_ports.items, update.binding orelse return error.UnsupportedVirtual, &.{}), shape, @intCast(tag), capture.contract, call_site, &reads);
                                                }
                                                try appendInstructions(allocator, edge_arena.allocator(), reads.items, edge.destination, &row.transitions);
                                            }
                                            continue;
                                        },
                                    } else {
                                        const target = ports.items[update.target];
                                        if (update.kind != .initialization or target.kind != .local_control) return error.UnsupportedVirtual;
                                        try reads.append(allocator, booleanWrite(target, true));
                                    }
                                } else if (capture.contract.transfers.len != 0 or (capture.rule != null and capture.rule.? == .construct)) return error.UnsupportedVirtual;
                                try appendInstructions(allocator, edge_arena.allocator(), reads.items, edge.destination, &row.transitions);
                                continue;
                            };
                            const selected_result = if (write != null) blk: {
                                // A call with no output ports still initializes
                                // its Void destination on a normal return.
                                if (callee.results.len == 0) {
                                    const update = write.?;
                                    const binding = update.binding orelse return error.UnsupportedBody;
                                    if (update.kind != .initialization or update.field != null or
                                        !@import("../global/types.zig").isBuiltin(graph, graph.binding(binding).ty, .Void))
                                        return error.UnsupportedBody;
                                    try close_borrows.append(allocator, booleanWrite(ports.items[update.target], true));
                                    break :blk null;
                                }
                                if (result_index >= callee.results.len) return error.UnsupportedBody;
                                break :blk callee.results[result_index];
                            } else null;
                            var requirements: std.ArrayList(effect_instruction.Instruction) = .empty;
                            defer requirements.deinit(allocator);
                            var worker_id: ?Graph.GlobalFunctionId = null;
                            if (invocation.callee != null and graph.function(invocation.callee.?).safety_primitive == .execution_lend) {
                                if (arguments.len != 2) return error.InvalidInterface;
                                worker_id = try workerTarget(graph, arguments[1].value);
                                const worker = try self.inferFlow(worker_id.?);
                                if (try self.checkWorker(callee, worker, .{
                                    .operations = &requirements,
                                    .diagnostics = .{ .sites = &sites, .source_sites = worker.diagnostic_sites, .call = call_site },
                                }) != null) return error.UnsupportedExecution;
                            }
                            const receiver_binding = if (invocation.capture) |capture| receiver: {
                                const bindings = if (invocation.callee) |id| graph.function(id).input_bindings else method.?.effect_inputs;
                                if (capture.call.self_input_index >= bindings.len) return error.InvalidInterface;
                                break :receiver graph.binding_refs.items[bindings.start + capture.call.self_input_index];
                            } else null;
                            var alternatives = callee.effects.effects.items;
                            var guarded: EffectSummary.Closure = .{};
                            defer guarded.deinit(allocator);
                            if (receiver_binding) |receiver| {
                                if (receiverRole(graph, callee.inputs, receiver)) |role| {
                                    guarded = try role.dispatch(allocator, alternatives, callee.inputCount());
                                    if (guarded.effects.items.len != 0) alternatives = guarded.effects.items;
                                }
                            }
                            var contracted: std.ArrayList(EffectSummary) = .empty;
                            defer {
                                for (contracted.items) |*effect| effect.deinit(allocator);
                                contracted.deinit(allocator);
                            }
                            if (invocation.capture) |capture| {
                                const dispatch = capture.call;
                                const contract = capture.contract;
                                const bindings = if (invocation.callee) |id| graph.function(id).input_bindings else method.?.effect_inputs;
                                var updates: std.ArrayList(effect_instruction.Instruction) = .empty;
                                defer updates.deinit(allocator);
                                // Publish the contract on normal exits only.
                                for (contract.invalidates) |ordinal| {
                                    if (ordinal >= bindings.len or ordinal >= arguments.len or ordinal == dispatch.self_input_index) return error.UnsupportedVirtual;
                                    const binding = graph.binding_refs.items[bindings.start + ordinal];
                                    const pointer = value_shape.describe(graph, graph.binding(binding).ty);
                                    if (pointer != .reference or !value_shape.isPlainValue(graph, pointer.reference.child)) return error.UnsupportedVirtual;
                                    const port = findValuePort(callee.inputs, binding, &.{}, .generation) orelse return error.UnsupportedVirtual;
                                    const reference = try resolveReadReference(graph, allocator, boundary.items, &snapshots, arguments[ordinal].value, &sites, &reads);
                                    try requireObservationAccess(allocator, reference, call_site, .{ .value = true }, &sites, &reads);
                                    try updates.append(allocator, semantics.retireObservation(port.property.region));
                                }
                                if (updates.items.len != 0) {
                                    try contracted.ensureTotalCapacity(allocator, alternatives.len);
                                    for (alternatives) |*effect| contracted.appendAssumeCapacity(try effect.thenInstructions(allocator, updates.items));
                                    alternatives = contracted.items;
                                }
                            }
                            const formal_inputs = callee.inputs;
                            const call_inputs = callee.inputCount();
                            const mapping = try allocator.alloc(u32, call_inputs + callee.outputs.len);
                            defer allocator.free(mapping);
                            var selected_origins: std.ArrayList(?layout_ports.Selection) = .empty;
                            defer selected_origins.deinit(allocator);
                            for (formal_inputs, mapping[0..formal_inputs.len], 0..) |formal, *slot, port_index| {
                                // Substitute the saved receiver exactly like a borrowed
                                // argument. Every child path starts at that same place.
                                const saved_receiver = if (formal.binding == receiver_binding) invocation.capture.?.reference else null;
                                const argument = if (saved_receiver != null) invocation.capture.?.call.handle else try namedArgument(graph, arguments, graph.binding(formal.binding).name);
                                errdefer if (self.failure == null) {
                                    self.failure = .{ .function = function, .site = argument };
                                };
                                if (formal.property.kind == .control) {
                                    if (snapshots.evaluated(argument)) |value| {
                                        if (value.property.kind != .local_control) return error.UnsupportedBody;
                                        slot.* = value.coordinate;
                                        continue;
                                    }
                                    const operand = graph.node(argument).content;
                                    if (operand == .binding_use) {
                                        if (locals.get(operand.binding_use)) |local| {
                                            slot.* = local;
                                            continue;
                                        }
                                    }
                                }
                                if (formal.property.kind == .control and valueFact(graph, graph.binding(formal.binding).ty) == .choice_tag) {
                                    const operand = graph.node(argument).content;
                                    slot.* = switch (operand) {
                                        .binding_use => |binding| choiceCoordinate(&locals, boundary.items, binding) orelse return error.UnsupportedBody,
                                        .choice_literal => |literal| EffectSummary.literalControlBinding(try choiceTag(graph, literal.choice_type, literal.variant)),
                                        else => return error.UnsupportedBody,
                                    };
                                    continue;
                                }
                                if (formal.property.kind == .variant_tag) {
                                    const source = ValueSource{ .site = argument, .path = formal.projections };
                                    slot.* = try propertyCoordinate(ports.items, try source.property(allocator, graph, boundary.items, &snapshots, .variant_tag));
                                    continue;
                                }
                                const argument_node = graph.node(argument).content;
                                const kind = formal.property.kind;
                                if (kind.isValueProperty()) {
                                    const indirect = formal.projections.len != 0 and formal.projections[0] == .dereference;
                                    if (!kind.isReceipt() and !indirect and argument_node != .move_value and snapshots.evaluated(argument) == null) return error.UnsupportedBody;
                                    const actual = if (indirect) actual: {
                                        const receiver = saved_receiver orelse try ownerBorrow(graph, &snapshots, boundary.items, argument) orelse
                                            try resolveStoredObservation(graph, allocator, boundary.items, &snapshots, argument, &.{}, .checked) orelse return error.UnsupportedProjection;
                                        const member = try relativeMember(&snapshots, boundary.items, receiver, formal.projections[1..]);
                                        if (receiver.originProperty()) |origin| {
                                            slot.* = try bindSelected(allocator, &selected_origins, formal_inputs.len, port_index, .{
                                                .origin = origin,
                                                .through = receiver.through,
                                                .member = member,
                                            });
                                            continue;
                                        }
                                        break :actual member.resolve(receiver.selection(), kind) orelse return error.UnsupportedProjection;
                                    } else actual: {
                                        const source: ValueSource = .{ .site = argument, .path = formal.projections };
                                        break :actual try source.property(allocator, graph, boundary.items, &snapshots, kind);
                                    };
                                    slot.* = try propertyCoordinate(ports.items, actual);
                                    // Account for an evaluated owner in the same partition
                                    // as the slots to which the callee can transfer it.
                                    if (owners.count() != 0 and kind == .value_custody and formal.projections.len == 0) {
                                        if (snapshots.evaluated(argument)) |value| {
                                            if (value.layout.len == 0 or owners.contains(actual)) return error.UnsupportedProjection;
                                            try owners.put(edge_arena.allocator(), actual, .{
                                                .source = .{ .value = OperandPort.view(value.layout, value.layout[0].binding, &.{}) },
                                            });
                                        }
                                    }
                                    if (!kind.isReceipt() and std.mem.indexOfScalar(u32, mapping[0..port_index], slot.*) != null)
                                        return error.UnsupportedBody;
                                    continue;
                                }
                                if (formal.property.kind != .control) {
                                    const borrow = saved_receiver orelse try ownerBorrow(graph, &snapshots, boundary.items, argument);
                                    const reference = try resolveArgumentReference(graph, allocator, boundary.items, &snapshots, argument, formal, borrow);
                                    if (formal.property.kind == .generation and try isAddressPort(graph, formal) and hasBackingPort(formal_inputs, formal.property.region))
                                        try validateBacking(snapshots.checked_inputs.items, allocator, allocator, reference, call_site, &sites, &reads);
                                    const capture: ?ErasedReceiver = if (saved_receiver != null and formal.projections.len != 0) .{
                                        .contract = @import("../global/contract_evidence.zig").virtualContractType(graph, invocation.capture.?.call) orelse return error.UnsupportedVirtualRole,
                                        .optional = guarded.effects.items.len != 0,
                                    } else null;
                                    slot.* = try self.bindReference(allocator, snapshots.arena, ports.items, callee, port_index, reference, capture, &selected_origins);
                                    continue;
                                }
                                const ordinal = control: {
                                    switch (try resolveControl(graph, input, argument)) {
                                        .literal => |value| {
                                            slot.* = EffectSummary.literalControlBinding(value);
                                            continue;
                                        },
                                        .input => |formal_index| break :control formal_index,
                                    }
                                };
                                const root = input[ordinal];
                                slot.* = for (boundary.items, 0..) |actual, coordinate| {
                                    if (actual.binding == root and actual.property.kind == formal.property.kind)
                                        break @intCast(coordinate);
                                } else return error.UnsupportedBody;
                            }
                            var backing_cursor: ?usize = null;
                            for (callee.outputs, mapping[call_inputs..][0..callee.outputs.len]) |formal, *slot| {
                                // Backing is a call output even when its owner
                                // travels through a modified argument.
                                if (Property.isLexicalRegion(formal.property.region)) {
                                    if (formal.binding != selected_result and std.mem.indexOfScalar(Graph.GlobalBindingId, callee.results, formal.binding) != null)
                                        return error.UnsupportedBody;
                                    // Each backing is a complete bundle in publication
                                    // order. Bind its properties together, independent
                                    // of how many addresses designate that storage.
                                    const next = backing_cursor orelse start: {
                                        const region = try privateBacking(graph, call_site);
                                        for (ports.items[backing_start..backing_end], backing_start..) |candidate, coordinate|
                                            if (candidate.region == region) break :start coordinate;
                                        return error.InvalidInterface;
                                    };
                                    if (next >= backing_end or ports.items[next].kind != formal.property.kind) return error.InvalidInterface;
                                    slot.* = @intCast(next);
                                    backing_cursor = next + 1;
                                    continue;
                                }
                                if (formal.binding != selected_result) {
                                    if (formal.property.kind.requiresDisposition()) return error.UnsupportedBody;
                                    slot.* = EffectSummary.discarded_result;
                                    continue;
                                }
                                const update = write.?;
                                slot.* = blk: {
                                    if (update.kind == .reference or update.kind == .owner) {
                                        if ((ports.items[update.target].kind == .occupancy and Property.isLexicalRegion(ports.items[update.target].region)) and
                                            (statement_site == null or graph.node(statement_site.?).content != .binding_declaration))
                                            return error.UnsupportedBody;
                                        const ty = try update.valueType(graph);
                                        if (!@import("../global/types.zig").equal(graph, ty, graph.binding(formal.binding).ty)) return error.UnsupportedBody;
                                        const kind = formal.property.kind.valueKind();
                                        const property = update.output(value_ports.items, formal.projections, kind) orelse return error.UnsupportedBody;
                                        break :blk try propertyCoordinate(ports.items, property);
                                    }
                                    const target = ports.items[update.target];
                                    const initializes_storage = update.kind == .initialization and formal.property.kind == .local_control and
                                        target.kind == .occupancy and Property.isLexicalRegion(target.region);
                                    if ((target.kind != formal.property.kind and !initializes_storage) or formal.projections.len != 0)
                                        return error.UnsupportedBody;
                                    break :blk update.target;
                                };
                            }
                            var context: DiagnosticProjection = .{ .sites = &sites, .source_sites = callee.diagnostic_sites, .call = call_site };
                            var storage_start: [startLexicalStorage(0, false).len + 2]effect_instruction.Instruction = undefined;
                            var continuation: []const effect_instruction.Instruction = &.{};
                            if (write) |update| if (statement_site) |statement| {
                                const target = ports.items[update.target];
                                const declaration = graph.node(statement).content;
                                if (update.binding) |binding|
                                    try commitPlaces(allocator, graph, write_places, binding, update.field orelse &.{}, statement, &sites, &close_borrows);
                                // Owner places were opened once at frame entry. A
                                // result fills the place without reopening its grants.
                                if (update.kind != .owner and target.kind == .occupancy and Property.isLexicalRegion(target.region) and declaration == .binding_declaration) {
                                    const writable = graph.binding(declaration.binding_declaration).mutability != .constant;
                                    const operations = startLexicalStorage(target.region, writable) ++ [_]effect_instruction.Instruction{
                                        clearStorageCustody(target.region),
                                        booleanWrite(target, true),
                                    };
                                    // Aggregate returns initialize their
                                    // individual leaves and then the whole slot.
                                    const length = if (update.kind == .reference) operations.len else operations.len - 1;
                                    storage_start = operations;
                                    continuation = storage_start[0..length];
                                }
                            };
                            if (callee.open_domains.len != 0 and invocation.capture != null) return error.UnsupportedVirtual;
                            const bindings = try domains.bindCall(allocator, call_site, callee, mapping[0..call_inputs], &selected_origins);
                            const result_vacancy = for (callee.outputs) |port| {
                                if (port.property.kind.requiresVacantResult())
                                    break try recordDiagnostic(allocator, &sites, call_site, DiagnosticSite.result_vacancy_step);
                            } else null;
                            if (block.action == .condition) {
                                storage_start[0] = guardInstruction(ports.items[write.?.target], edge.outcome == .matched);
                                continuation = storage_start[0..1];
                            }
                            for (formal_inputs, 0..) |formal, ordinal| {
                                if (!formal.stored_observation or mapping[ordinal] >= boundary.items.len) continue;
                                const actual = boundary.items[mapping[ordinal]];
                                if (!actual.stored_observation) continue;
                                for (alternatives) |*effect| {
                                    if (!effect.has_normal_exit or effect.exitPreservesEntry(ordinal)) continue;
                                    try reflectProjection(allocator, graph, boundary.items, actual, &close_borrows);
                                    break;
                                }
                            }
                            if (close_borrows.items.len != 0) {
                                try close_borrows.appendSlice(allocator, continuation);
                                continuation = close_borrows.items;
                            }
                            const arena = edge_arena.allocator();
                            const call_transition: EffectSummary.CallTransition = .{
                                .frame = frame,
                                .worker = worker_id,
                                .staging = staging,
                                .coordinates = try arena.dupe(u32, mapping),
                                .origins = try arena.dupe(?layout_ports.Selection, selected_origins.items),
                                .arguments = try arena.dupe(effect_instruction.Instruction, reads.items),
                                .continuation = try arena.dupe(effect_instruction.Instruction, continuation),
                                .result_vacancy = result_vacancy,
                                .input_count = call_inputs,
                            };
                            for (alternatives) |*alternative| {
                                if (selected_origins.items.len != 0 and alternative.has_normal_exit) {
                                    for (formal_inputs, 0..) |formal, port| {
                                        if (alternative.exitPreservesEntry(port)) continue;
                                        // The graph validates aliasing and renewal after
                                        // resolving the selection. Only type checks belong here.
                                        if (formal.property.kind != .generation or selected_origins.items[port] == null or alternative.reflectsWrites(port)) continue;
                                        if (try isAddressPort(graph, formal)) {
                                            for (formal_inputs, 0..) |other, backing_port| {
                                                if (other.property.region == formal.property.region and other.property.kind == .backing_valid and
                                                    alternative.exitIsBooleanConstant(backing_port, false)) break;
                                            } else return error.UnsupportedBody;
                                            continue;
                                        }
                                        var ty = graph.binding(formal.binding).ty;
                                        for (formal.projections) |step|
                                            ty = value_shape.projectedType(graph, ty, step) orelse return error.UnsupportedBody;
                                        const pointer = graph.semanticType(ty);
                                        if (pointer != .pointer) return error.UnsupportedBody;
                                        if (!value_shape.isPlainValue(graph, pointer.pointer.child) and !alternative.vacatesOwner(formal.property.region)) return error.UnsupportedBody;
                                    }
                                }
                                try row.transitions.ensureUnusedCapacity(allocator, 1);
                                var effect = try alternative.bindDiagnostics(allocator, .{ .context = &context, .resolve = DiagnosticProjection.resolve });
                                errdefer effect.deinit(allocator);
                                if (requirements.items.len != 0) {
                                    var stream: effect_instruction.Instruction.Cursor = .{ .remaining = requirements.items };
                                    var entry = try effect.publishOnInterface(allocator, &stream);
                                    defer entry.deinit(allocator);
                                    const checked = try entry.then(allocator, &effect);
                                    effect.deinit(allocator);
                                    effect = checked;
                                }
                                row.transitions.appendAssumeCapacity(.{
                                    .effect = effect,
                                    .call_transition = call_transition,
                                    .openings = try domains.openings(bindings, &effect),
                                    .target = edge.destination,
                                });
                            }
                            continue;
                        }
                    }
                    if (statement_site) |statement| {
                        if (destruction) |plan| {
                            var cleanup = plan;
                            if (cleanup.allow_untracked_complete) return error.UnsupportedCleanup;
                            const arena = edge_arena.allocator();
                            var activation_ops: std.ArrayList(effect_instruction.Instruction) = .empty;
                            defer activation_ops.deinit(allocator);
                            var path: std.ArrayList(Projection) = .empty;
                            const explicit = cleanup.target == .explicit;
                            const place: Place = switch (cleanup.target) {
                                .automatic => |binding| .{ .binding = binding },
                                .explicit => |operand| try Place.resolve(graph, boundary.items, &snapshots, .{ .indirect = operand }, .{ .allocator = arena, .reverse = &path }),
                            };
                            const binding = place.binding;
                            const owner = if (explicit)
                                try place.requireConsumption(allocator, graph, boundary.items, value_ports.items, statement, .destroy, &sites, &activation_ops)
                            else
                                ownerPorts(ownerRegion(boundary.items, value_ports.items, binding) orelse return error.UnsupportedCleanup);
                            if (block.cleanup == .field or block.cleanup == .variant) {
                                const step = if (block.cleanup == .field) block.cleanup.field else block.cleanup.variant;
                                var ancestor: ?u32 = step;
                                while (ancestor) |position| {
                                    const link = flow.cleanup_steps[position];
                                    const member = graph.auto_deinit_fields.items[link.field];
                                    try path.append(arena, if (member.is_variant) .{ .variant = member.field_index } else .{ .field = member.field_index });
                                    ancestor = link.parent;
                                }
                                std.mem.reverse(Projection, path.items);
                                if (block.cleanup == .variant) {
                                    const tag = findValuePort(value_ports.items, binding, path.items, .variant_tag) orelse
                                        findValuePort(boundary.items, binding, path.items, .variant_tag) orelse return error.UnsupportedCleanup;
                                    try appendInstructions(allocator, edge_arena.allocator(), &.{guardInstruction(tag.property, edge.outcome == .matched)}, edge.destination, &row.transitions);
                                    continue;
                                }
                                const field = graph.auto_deinit_fields.items[flow.cleanup_steps[step].field];
                                cleanup.deinit_fn = field.deinit_fn;
                                cleanup.input = field.input;
                                cleanup.self_field_index = field.self_field_index;
                            }
                            // Only report an unavailable effect if its activation
                            // check survives composition with the incoming state.
                            var cleanup_site: DiagnosticSite = .{ .operation = statement, .call = null, .step = 0, .deferred = error.UnsupportedCleanup };
                            const publication = try self.cleanupPublication(cleanup, &cleanup_site);
                            if (explicit and publication == null) {
                                self.failure = .{ .function = function, .site = cleanup_site.operation };
                                return cleanup_site.deferred.?;
                            }
                            const projected = place.member().len != 0;
                            if (explicit) {
                                if (projected and !place.through()) try place.requireIndependent(graph);
                                if (self.annotations) |annotations| {
                                    try annotations.setCall(allocator, statement, .{ .consumes_auto_deinit = cleanup.target.explicit });
                                }
                            }
                            const owner_path = custodyPath(path.items);
                            const custody = if (owner_path.len == 0 or (place.through() and !projected)) owner[0] else blk: {
                                const leaf = findValuePort(value_ports.items, binding, owner_path, .value_custody) orelse
                                    findValuePort(boundary.items, binding, owner_path, .value_custody) orelse return error.UnsupportedCleanup;
                                break :blk leaf.property;
                            };
                            // Every destruction has the same postcondition. A
                            // destructor call delays it until normal return.
                            var retirement: std.ArrayList(effect_instruction.Instruction) = .empty;
                            const whole = !projected and block.cleanup != .field;
                            if (whole or owner_path.len != 0)
                                try retireSubtree(arena, boundary.items, value_ports.items, binding, owner_path, &retirement, try recordDiagnostic(allocator, &sites, statement, DiagnosticSite.execution_disposal_step));
                            if (whole) try vacate(arena, &retirement, owner[1]);
                            // The selecting operand now names the vacant position.
                            // Reads still require custody. Earlier copies keep their
                            // old version, including copies made by the destructor.
                            if (projected) if (place.selected) |writer| {
                                const field = writer.selection.?.owner orelse return error.UnsupportedProjection;
                                if (field.region != custody.region) return error.UnsupportedProjection;
                                try retirement.append(arena, .{ .operation = .{ .access_observation = .{
                                    .source = .stored(writer.region),
                                    .use = .{ .commit = null },
                                } } });
                            };
                            if (whole and custody.kind == .custody and block.cleanup != .finish) {
                                try retirement.append(arena, .{
                                    .operation = .{ .property = .{ .target = custody, .action = .destroy_custody } },
                                    .diagnostic = try recordDiagnostic(allocator, &sites, statement, DiagnosticSite.cleanup_retirement_step),
                                });
                            }
                            if (block.cleanup == .finish) {
                                var operations: std.ArrayList(effect_instruction.Instruction) = .empty;
                                defer operations.deinit(allocator);
                                try operations.appendSlice(allocator, activation_ops.items);
                                try operations.appendSlice(allocator, retirement.items);
                                if (whole) try operations.append(allocator, .{ .operation = .{ .property = .{ .target = custody, .action = .clear_custody } } });
                                try appendInstructions(allocator, edge_arena.allocator(), operations.items, edge.destination, &row.transitions);
                                continue;
                            }
                            if (publication) |callee| {
                                const effects = callee.effects.effects.items;
                                const receiver = if (projected or block.cleanup == .field)
                                    field_receiver orelse return error.UnsupportedCleanup
                                else if (custody.kind == .custody)
                                    custody.region
                                else
                                    try lexicalOwner(binding);
                                const direct = owner[0].region == receiver;

                                // Materialize the consuming argument in lexical storage.
                                // Only normal returns reach the storage retirement below.
                                const open = startLexicalStorage(receiver, true) ++ [_]effect_instruction.Instruction{.{
                                    .operation = .{ .property = .{ .target = .{ .region = receiver, .kind = .custody }, .source = custody, .action = .move_linear } },
                                    .diagnostic = try recordDiagnostic(allocator, &sites, statement, DiagnosticSite.cleanup_retirement_step),
                                }} ++
                                    [_]effect_instruction.Instruction{booleanWrite(.{ .region = receiver, .kind = .occupancy }, true)};
                                var arguments_ops: std.ArrayList(effect_instruction.Instruction) = .empty;
                                try arguments_ops.appendSlice(arena, activation_ops.items);
                                if (!explicit) try arguments_ops.append(arena, guardInstruction(owner[1], true));
                                if (block.cleanup == .field and owner_path.len != 0) {
                                    // The envelope can remain occupied after explicit
                                    // field destruction. Skip only the vacant child.
                                    const available: effect_instruction.Instruction = .{ .operation = .{ .property = .{
                                        .target = custody,
                                        .action = .{ .require_available = true },
                                    } } };
                                    var vacant = available;
                                    vacant.operation.property.action = .{ .require_available = false };
                                    try appendInstructions(allocator, arena, &.{ guardInstruction(owner[1], true), vacant }, edge.destination, &row.transitions);
                                    try arguments_ops.append(arena, available);
                                }
                                const activation_end = if (explicit) 0 else arguments_ops.items.len;
                                // Check the carrier after the activation guards. A
                                // temporary receiver cannot authorize its own extraction.
                                if (!explicit and owner[1].kind == .occupancy)
                                    try arguments_ops.append(arena, try placeGrant(allocator, &sites, statement, owner[1].region, .write));
                                if (!direct) try arguments_ops.appendSlice(arena, &open);
                                const mapping = try arena.alloc(u32, callee.inputCount());
                                var origins: std.ArrayList(?layout_ports.Selection) = .empty;
                                for (callee.inputs, mapping[0..callee.inputs.len], 0..) |formal, *slot, ordinal| {
                                    if (formal.projections.len == 0) {
                                        slot.* = try propertyCoordinate(ports.items, .{ .region = receiver, .kind = if (formal.property.kind == .generation_snapshot) .generation else formal.property.kind });
                                        continue;
                                    }
                                    if (formal.projections[0] != .dereference) return error.UnsupportedCleanup;
                                    const selected = try std.mem.concat(arena, Projection, &.{ path.items, formal.projections[1..] });
                                    const kind = formal.property.kind;
                                    if (kind.isValueProperty() or kind == .variant_tag) {
                                        const leaf = place.property(boundary.items, value_ports.items, selected, kind) orelse return error.UnsupportedCleanup;
                                        slot.* = try propertyCoordinate(ports.items, leaf);
                                        continue;
                                    }
                                    const reference = try storedPath(boundary.items, &snapshots, binding, selected) orelse return error.UnsupportedCleanup;
                                    if (formal.property.kind == .generation and try isAddressPort(graph, formal) and hasBackingPort(callee.inputs, formal.property.region))
                                        try validateBacking(snapshots.checked_inputs.items, allocator, arena, reference, statement, &sites, &arguments_ops);
                                    slot.* = try self.bindReference(arena, arena, ports.items, callee, ordinal, reference, null, &origins);
                                }
                                if (!direct) try retirement.appendSlice(arena, &.{
                                    booleanWrite(.{ .region = receiver, .kind = .occupancy }, false),
                                    .{ .operation = .{ .retire_storage = receiver }, .diagnostic = try recordDiagnostic(allocator, &sites, statement, DiagnosticSite.cleanup_retirement_step) },
                                });
                                const bindings = try domains.bindCall(arena, statement, callee, mapping, &origins);
                                const call: EffectSummary.CallTransition = .{
                                    .input_count = mapping.len,
                                    .coordinates = mapping,
                                    .origins = origins.items,
                                    .arguments = arguments_ops.items[activation_end..],
                                    .continuation = retirement.items,
                                };
                                try row.transitions.ensureUnusedCapacity(allocator, effects.len + 1);
                                var context: DiagnosticProjection = .{ .sites = &sites, .source_sites = callee.diagnostic_sites, .call = statement };
                                for (effects) |*alternative| {
                                    row.transitions.appendAssumeCapacity(.{
                                        .effect = try alternative.bindDiagnostics(allocator, .{ .context = &context, .resolve = DiagnosticProjection.resolve }),
                                        .accesses = arguments_ops.items[0..activation_end],
                                        .call_transition = call,
                                        .openings = try domains.openings(bindings, alternative),
                                        .target = edge.destination,
                                    });
                                }
                                if (explicit) continue;
                                try appendInstructions(allocator, arena, &.{guardInstruction(owner[1], false)}, edge.destination, &row.transitions);
                            } else {
                                const variants = if (cleanup.deinit_fn == null)
                                    @import("../global/types.zig").variants(graph, graph.binding(binding).ty)
                                else
                                    null;
                                var operations: std.ArrayList(effect_instruction.Instruction) = .empty;
                                defer operations.deinit(allocator);
                                const diagnostic = try internSite(allocator, &sites, cleanup_site);
                                if (variants) |range| {
                                    try appendInstructions(allocator, edge_arena.allocator(), &.{guardInstruction(owner[1], false)}, edge.destination, &row.transitions);
                                    try operations.append(allocator, guardInstruction(owner[1], true));
                                    for (graph.variants.items[range.start..][0..range.len], 0..) |variant, ordinal| {
                                        const payload = variant.payload_type orelse continue;
                                        if (!value_shape.containsCustody(graph, payload)) continue;
                                        const tag = variantTag(boundary.items, value_ports.items, binding, @intCast(ordinal)) orelse return error.UnsupportedCleanup;
                                        var check = guardInstruction(tag, false);
                                        check.diagnostic = diagnostic;
                                        try operations.append(allocator, check);
                                    }
                                    try clearOwner(allocator, &operations, owner);
                                } else {
                                    // A projected cleanup is active only while its own custody survives.
                                    var check: effect_instruction.Instruction = if (block.cleanup == .field and owner_path.len != 0)
                                        .{ .operation = .{ .property = .{ .target = custody, .action = .{ .require_available = false } } } }
                                    else
                                        guardInstruction(owner[1], false);
                                    check.diagnostic = diagnostic;
                                    try operations.append(allocator, check);
                                }
                                try appendInstructions(allocator, edge_arena.allocator(), operations.items, edge.destination, &row.transitions);
                            }
                            continue;
                        }
                    }
                    try row.transitions.ensureUnusedCapacity(allocator, 1);
                    const accesses: []const effect_instruction.Instruction = switch (block.action) {
                        .destination => unreachable,
                        .initialize_once => |statement| blk: {
                            const grant = try initializationGrant(graph.node(statement).content.assignment.binding);
                            break :blk try edge_arena.allocator().dupe(effect_instruction.Instruction, &.{
                                .{
                                    .operation = .{ .property = .{ .target = grant, .action = .{ .require = true } } },
                                    .diagnostic = try recordDiagnostic(allocator, &sites, statement, DiagnosticSite.initialization_step),
                                },
                                booleanWrite(grant, false),
                            });
                        },
                        .none => &.{},
                        .leave_scope => |scope| blk: {
                            const block_nodes = graph.blocks.items[@intFromEnum(scope)].nodes;
                            var operations: std.ArrayList(effect_instruction.Instruction) = .empty;
                            defer operations.deinit(allocator);
                            for (graph.node_refs.items[block_nodes.start..][0..block_nodes.len]) |site| {
                                const node = graph.node(site).content;
                                if (node != .binding_declaration) continue;
                                for (local_places) |place| {
                                    if (place.binding == node.binding_declaration and place.property.kind == .generation) try operations.append(allocator, .{
                                        .operation = .{ .end_storage_lifetime = .{ .region = place.property.region, .cause = .scope } },
                                        .diagnostic = try recordDiagnostic(allocator, &sites, site, DiagnosticSite.execution_expiry_step),
                                    });
                                }
                                const region = lexicalBindingRegion(&snapshots, node.binding_declaration) orelse continue;
                                try operations.append(allocator, .{
                                    .operation = .{ .end_storage_lifetime = .{ .region = region, .cause = .scope } },
                                    .diagnostic = try recordDiagnostic(allocator, &sites, site, DiagnosticSite.execution_expiry_step),
                                });
                            }
                            if (operations.items.len == 0) break :blk &.{};
                            try appendInstructions(allocator, edge_arena.allocator(), operations.items, edge.destination, &row.transitions);
                            continue;
                        },
                        .statement, .produce => blk: {
                            const statement = statement_site orelse block.action.produce.expression;
                            const node = graph.node(statement).content;
                            const primitive_call = if (write) |update| checkedObservationCall(graph, callProjection(graph, update.operand).site) else if (node == .binding_declaration) result: {
                                const initializer = graph.binding(node.binding_declaration).initialization orelse break :result null;
                                break :result checkedObservationCall(graph, callProjection(graph, initializer).site);
                            } else if (node == .function_call and node.function_call.callee_value == null) node.function_call else null;
                            if (primitive_call) |call| {
                                const function_info = graph.function(call.callee);
                                const registry = @import("../primitives/registry.zig");
                                const primitive = function_info.safety_primitive;
                                const transfer = registry.forPrimitive(primitive);
                                if (primitive == .recover_ordinary) {
                                    const arguments = try selectedCallArguments(graph, call.input, function_info.input);
                                    if (arguments.len != 1) return error.InvalidInterface;
                                    const address = graph.node(arguments[0].value).content;
                                    if (address != .address_of) return error.UnsupportedSharing;
                                    const region = try sharingRegion(graph, allocator, &snapshots, address.address_of);
                                    var ops: std.ArrayList(effect_instruction.Instruction) = .empty;
                                    defer ops.deinit(allocator);
                                    try transitionSharing(allocator, region, statement, false, &sites, &ops);
                                    try appendInstructions(allocator, edge_arena.allocator(), ops.items, edge.destination, &row.transitions);
                                    continue;
                                }
                                if (transfer.value == .execution_input or primitive == .execution_output) {
                                    const binding = ingress orelse return error.UnsupportedExecution;
                                    if (primitive == .execution_input and (node != .binding_declaration or node.binding_declaration != binding)) return error.UnsupportedExecution;
                                    const arguments = try selectedCallArguments(graph, call.input, function_info.input);
                                    if (arguments.len != 2 or input.len != 1) return error.UnsupportedExecution;
                                    const invocation = graph.node(arguments[0].value).content;
                                    if (invocation != .binding_use or invocation.binding_use != input[0] or !(uses.get(input[0]) orelse Uses{}).stable())
                                        return error.UnsupportedExecution;
                                    var reads: std.ArrayList(effect_instruction.Instruction) = .empty;
                                    defer reads.deinit(allocator);
                                    const receipt = findValuePort(boundary.items, binding, &.{}, .execution_receipt) orelse return error.InvalidInterface;
                                    try appendAccessCheck(allocator, &sites, &reads, statement, DiagnosticSite.execution_required_step, .{
                                        .target = receipt.property,
                                        .action = .{ .require_available = true },
                                    });
                                    if (primitive == .execution_input) {
                                        _ = try observeReference(allocator, graph, boundary.items, &snapshots, arguments[1].value, statement, &sites, &reads);
                                    } else {
                                        if (node != .function_call) return error.UnsupportedExecution;
                                        try evaluate.readArgument(arguments[1].value, &reads);
                                        const slot = output_slot orelse return error.InvalidInterface;
                                        const region = slot.region;
                                        const destination: ReferenceOperand = .{
                                            .region = region,
                                            .observation = .{ .region = region, .kind = .generation_snapshot },
                                        };
                                        try reads.append(allocator, .{ .operation = .{ .access_observation = .{
                                            .source = destination,
                                            .use = .{ .write = .{
                                                .validation = try observationValidation(allocator, statement, .write, &sites),
                                                .operands = &.{},
                                                .read_authority = try recordDiagnostic(allocator, &sites, statement, DiagnosticSite.read_authority_step),
                                                .authority = try recordDiagnostic(allocator, &sites, statement, DiagnosticSite.write_authority_step),
                                                .mode = .{ .initialize = try recordDiagnostic(allocator, &sites, statement, DiagnosticSite.output_vacancy_step) },
                                            } },
                                        } } });
                                    }
                                    try appendInstructions(allocator, edge_arena.allocator(), reads.items, edge.destination, &row.transitions);
                                    continue;
                                }
                                if (transfer.value == .depend_on or transfer.value == .restrict_reference) {
                                    const update = write orelse return error.UnsupportedBody;
                                    const target = ports.items[update.target];
                                    const result = value_shape.describe(graph, try update.valueType(graph));
                                    if (target.kind != .reference_origin or update.field != null or result != .reference)
                                        return error.UnsupportedBody;
                                    const arguments = try selectedCallArguments(graph, call.input, function_info.input);
                                    if (arguments.len != 2) return error.InvalidInterface;
                                    var ops: std.ArrayList(effect_instruction.Instruction) = .empty;
                                    defer ops.deinit(allocator);
                                    const source = arguments[0].value;
                                    const anchor = arguments[1].value;
                                    try accessValue(allocator, graph, boundary.items, &snapshots, source, .read, &sites, &ops);
                                    try accessValue(allocator, graph, boundary.items, &snapshots, anchor, .read, &sites, &ops);
                                    const borrow = primitive == .trusted_opaque_borrow;
                                    if (borrow and !value_shape.isPlainValue(graph, result.reference.child))
                                        return error.UnsupportedOpaquePayload;
                                    const original = try resolveStoredObservation(graph, allocator, boundary.items, &snapshots, source, &.{}, .unavailable) orelse return error.UnsupportedProjection;
                                    const bound = try resolveStoredObservation(graph, allocator, boundary.items, &snapshots, anchor, &.{}, .unavailable) orelse return error.UnsupportedProjection;
                                    try ops.append(allocator, .{
                                        .operation = .{ .observe = .{
                                            .source = original,
                                            .destination = target.region,
                                            .mode = if (borrow) .{ .borrow = .{
                                                .bound = bound,
                                                .writable = result.reference.mutability == .read_write,
                                            } } else .{ .restrict = bound },
                                        } },
                                        .diagnostic = try recordDiagnostic(allocator, &sites, statement, DiagnosticSite.read_backing_step),
                                    });
                                    try appendInstructions(allocator, edge_arena.allocator(), ops.items, edge.destination, &row.transitions);
                                    continue;
                                }
                                const receipt_check = transfer.value == .empty and function_info.output.len == 0 and transfer.requires_storage_input != null;
                                const acquisition = if (transfer.value == .fresh_storage)
                                    try privateBacking(graph, if (write) |update| callProjection(graph, update.operand).site else statement)
                                else
                                    null;
                                const derived = transfer.value == .selected_storage;
                                const view = transfer.value == .reference_view and !registry.preservesReferenceStorage(graph, function_info);
                                const attach = (acquisition != null or derived or view or transfer.value == .inherited_storage or transfer.value == .inherited_reference) and function_info.output.len == 1;
                                const retire = transfer.value == .retire_storage;
                                if (attach and write == null and node != .function_call) return error.UnsupportedStorageEstablishment;
                                const movement = registry.opaqueTransfer(primitive);
                                const slot_transfer = if (movement) |move| move.storage != null or move.source == .slot else false;
                                const empty_domain = transfer.opaque_state == .mark_empty and transfer.value == .opaque_mark_empty;
                                if (slot_transfer or transfer.input == .none and (empty_domain or (transfer.opaque_state == .none and
                                    (receipt_check or attach or transfer.observed_storage_input != null))))
                                {
                                    const accesses = registry.memoryAccesses(primitive) orelse return error.UnsupportedBody;
                                    const arguments = try selectedCallArguments(graph, call.input, function_info.input);
                                    var reads: std.ArrayList(effect_instruction.Instruction) = .empty;
                                    defer reads.deinit(allocator);
                                    const formals = graph.fields.items[function_info.input.start..][0..function_info.input.len];
                                    const payload = if (slot_transfer) try opaquePayload(graph, function_info, movement.?) else null;
                                    const tracked = if (payload) |ty| !value_shape.isPlainValue(graph, ty) else false;
                                    if (tracked and (movement.?.storage == null or !value_shape.transport(graph, payload.?).carriesState()))
                                        return error.UnsupportedOpaquePayload;
                                    var domain_use: DomainUse = .{
                                        .layout = &domains,
                                        .payload = if (tracked) payload else null,
                                        .insert = tracked and movement.?.source == .value,
                                        .empty = empty_domain,
                                    };
                                    const insert_operand = if (tracked and movement.?.source == .value)
                                        try primitiveArgument(graph, formals, arguments, movement.?.source.value)
                                    else
                                        null;
                                    const payload_result = if (slot_transfer and !tracked)
                                        try plainResult(graph, payload.?, movement.?, write, ports.items)
                                    else
                                        null;
                                    for (arguments) |argument| {
                                        if (insert_operand != null and argument.value == insert_operand.?) continue;
                                        // Only transient anchors can use an enclosing footprint.
                                        // Retain the full operand for the lifetime check below.
                                        const operand = for (transfer.required_live_inputs) |path| {
                                            if (path.input_index >= formals.len) return error.InvalidInterface;
                                            if (!attach and std.mem.eql(u8, graph.text(formals[path.input_index].name), graph.text(argument.name)))
                                                break try borrowFootprint(graph, argument.value, .read_write);
                                        } else argument.value;
                                        try evaluate.readArgument(operand, &reads);
                                    }
                                    var dependency: ?ReferenceOperand = if (view)
                                        try resolveReference(graph, allocator, boundary.items, &snapshots, try primitiveArgument(graph, formals, arguments, 0), &.{})
                                    else
                                        null;
                                    for (transfer.required_live_inputs) |path| {
                                        if (path.projections.len != 0 or path.storage_domain != null) return error.UnsupportedBody;
                                        const argument = try primitiveArgument(graph, formals, arguments, path.input_index);
                                        if (attach) {
                                            if (dependency != null) return error.InvalidInterface;
                                            dependency = try observeReference(allocator, graph, boundary.items, &snapshots, argument, statement, &sites, &reads);
                                        } else {
                                            const witness = if (tracked or empty_domain) &domain_use else null;
                                            try requireStorageAccess(allocator, graph, boundary.items, &snapshots, argument, statement, .{ .observe = witness }, &sites, &reads);
                                        }
                                    }
                                    const transfer_member = if (tracked or empty_domain)
                                        domain_use.selected orelse return error.UnsupportedOpaquePayload
                                    else
                                        null;
                                    for (accesses) |access| {
                                        if (access.backing or access.target.projections.len != 0 or access.target.storage_domain != null)
                                            return error.UnsupportedBody;
                                        const argument = try primitiveArgument(graph, formals, arguments, access.target.input_index);
                                        if (access.mode == .read) {
                                            try requireStorageAccess(allocator, graph, boundary.items, &snapshots, argument, statement, .read, &sites, &reads);
                                        } else if (slot_transfer and access.mode == .write) {
                                            // The trusted slot contract covers occupancy and separation.
                                            // Both endpoints still require live backing and write access.
                                            const reference = try resolveReference(graph, allocator, boundary.items, &snapshots, argument, &.{});
                                            try requireObservationAccess(allocator, reference, statement, .{ .opaque_slot = .{
                                                .inputs = snapshots.checked_inputs.items,
                                                .witness = if (transfer_member) |local| try local.witness(&evaluate, statement, .endpoint, insert_operand != null) else null,
                                            } }, &sites, &reads);
                                        } else return error.UnsupportedBody;
                                    }
                                    if (transfer.requires_storage_input orelse transfer.consumes_storage_input) |ordinal| {
                                        const demand = try primitiveArgument(graph, formals, arguments, ordinal);
                                        const source: ValueSource = .{ .site = demand, .path = &.{} };
                                        const receipt = try source.property(allocator, graph, boundary.items, &snapshots, .acquisition_receipt);
                                        if (acquisition) |region| {
                                            try reads.append(allocator, .{
                                                .operation = .{ .establish_storage = .{
                                                    .receipt = receipt,
                                                    .region = region,
                                                    .vacant = try recordDiagnostic(allocator, &sites, statement, DiagnosticSite.cleanup_retirement_step),
                                                } },
                                                .diagnostic = try recordDiagnostic(allocator, &sites, statement, DiagnosticSite.receipt_required_step),
                                            });
                                        } else try appendAccessCheck(allocator, &sites, &reads, statement, DiagnosticSite.receipt_required_step, .{
                                            .target = receipt,
                                            .action = if (transfer.consumes_storage_input != null) .consume_receipt else .{ .require_available = true },
                                        });
                                    }
                                    var backing: ?ReferenceOperand = if (acquisition) |region| .current(region) else null;
                                    if (transfer.observed_storage_input) |path| {
                                        if (path.storage_domain != null) return error.UnsupportedBody;
                                        const operand = try primitiveArgument(graph, formals, arguments, path.input_index);
                                        const address = if (path.projections.len == 0)
                                            try resolveReadReference(graph, allocator, boundary.items, &snapshots, operand, &sites, &reads)
                                        else
                                            try resolveReference(graph, allocator, boundary.items, &snapshots, operand, path.projections);
                                        backing = address;
                                        if (address.originProperty() == null) {
                                            // Only a formal backing can defer its provenance proof to the caller.
                                            try requireFormalBacking(snapshots.checked_inputs.items, address);
                                            try accessValue(allocator, graph, boundary.items, &snapshots, operand, .read, &sites, &reads);
                                            if (!retire) try requireLiveObservation(allocator, address, statement, &sites, &reads);
                                            // Retirement must leave independent borrowed capabilities intact.
                                            if (retire) for (boundary.items) |other| {
                                                if (other.property.kind != .generation or other.property.region == address.region or try isAddressPort(graph, other)) continue;
                                                try reads.append(allocator, .{
                                                    .operation = .{ .require_separation = .{ .relation = .identity, .operands = .{
                                                        .{ .region = address.region, .kind = .generation }, other.property,
                                                    } } },
                                                    .diagnostic = try recordDiagnostic(allocator, &sites, statement, DiagnosticSite.separation_step),
                                                });
                                            };
                                        } else if (!retire) {
                                            try validateBacking(snapshots.checked_inputs.items, allocator, allocator, address, statement, &sites, &reads);
                                        }
                                        if (retire) try requireObservationAccess(allocator, address, statement, .retire, &sites, &reads);
                                    }
                                    // Only the observation travels with the address.
                                    // Parent access rights and custody stay in place.
                                    if (attach) if (write) |update| {
                                        const target = ports.items[update.target];
                                        if (target.kind != .reference_origin or update.field != null) return error.UnsupportedStorageEstablishment;
                                        const result = value_shape.Value.fromType(graph, try update.valueType(graph));
                                        if (if (derived or view or transfer.value == .inherited_reference) result.shape != .reference else !result.carries_address)
                                            return error.UnsupportedStorageEstablishment;
                                        const source = dependency orelse return error.InvalidInterface;
                                        if (acquisition != null or derived) {
                                            try reads.append(allocator, .{
                                                .operation = .{ .observe = .{
                                                    .source = backing orelse return error.UnsupportedStorageEstablishment,
                                                    .destination = target.region,
                                                    .mode = if (derived) .{ .select_slot = source } else .{ .restrict = source },
                                                } },
                                                .diagnostic = try recordDiagnostic(allocator, &sites, statement, DiagnosticSite.read_backing_step),
                                            });
                                        } else {
                                            try reads.append(allocator, .{
                                                .operation = .{ .observe = .{ .source = source, .destination = target.region, .mode = .lifetime } },
                                                .diagnostic = try recordDiagnostic(allocator, &sites, statement, DiagnosticSite.read_backing_step),
                                            });
                                        }
                                    };
                                    if (transfer_member) |local| {
                                        if (empty_domain) {
                                            try local.exhaust(&evaluate, statement, &reads);
                                        } else {
                                            try local.transfer(&evaluate, statement, insert_operand, write, &reads);
                                            if (write) |out| if (out.binding) |binding|
                                                try commitPlaces(allocator, graph, write_places, binding, out.field orelse &.{}, statement, &sites, &reads);
                                        }
                                        try appendInstructions(allocator, edge_arena.allocator(), reads.items, edge.destination, &row.transitions);
                                        if (!empty_domain and insert_operand == null)
                                            row.transitions.items[row.transitions.items.len - 1].openings = try edge_arena.allocator().dupe(DomainOpening, &.{.{ .domain = local, .destination = local.selected.items[0] }});
                                        continue;
                                    }
                                    if (payload_result) |result| {
                                        const target = ports.items[result.target];
                                        if (result.kind != .initialization) {
                                            try appendDecision(allocator, edge_arena.allocator(), &reads, target, edge.destination, &row.transitions);
                                            continue;
                                        }
                                        try reads.append(allocator, booleanWrite(target, true));
                                    }
                                    try appendInstructions(allocator, edge_arena.allocator(), reads.items, edge.destination, &row.transitions);
                                    continue;
                                }
                            }
                            if (write) |update| {
                                const target = ports.items[update.target];
                                if (update.kind == .owner) {
                                    if (update.field != null) return error.UnsupportedBody;
                                    var operations: std.ArrayList(effect_instruction.Instruction) = .empty;
                                    defer operations.deinit(allocator);
                                    const occupied = ownerPorts(target.region)[1];
                                    try appendAccessCheck(allocator, &sites, &operations, statement, DiagnosticSite.cleanup_retirement_step, .{
                                        .target = occupied,
                                        .action = .{ .require = false },
                                    });
                                    try evaluate.initializeOwner(update, update.operand, &operations);
                                    try operations.append(allocator, booleanWrite(occupied, true));
                                    if (block.operand == .replacement and node == .pointer_assignment) {
                                        // Only the observation used for this write sees
                                        // the new value. Earlier copies remain stale.
                                        const place = Place.indirect(graph, &snapshots, node.pointer_assignment.pointer) orelse return error.UnsupportedReplacement;
                                        if (place.via) |via| try transportObservation(allocator, via.observation.region, .current(target.region), statement, &sites, &operations);
                                    }
                                    try appendInstructions(allocator, edge_arena.allocator(), operations.items, edge.destination, &row.transitions);
                                    continue;
                                }
                                if (update.kind == .reference) {
                                    var operations: std.ArrayList(effect_instruction.Instruction) = .empty;
                                    defer operations.deinit(allocator);
                                    if (update.field) |field| {
                                        _ = try accessPartition(allocator, graph, &snapshots, update.binding orelse return error.InvalidInterface, field, statement, .write, &sites, &operations);
                                    }
                                    const prefix = update.field orelse &.{};
                                    const operand = graph.node(update.operand).content;
                                    if (isShare(graph, update.operand)) {
                                        const source = try resolveReference(graph, allocator, boundary.items, &snapshots, update.operand, &.{});
                                        if (source.observation.kind != .generation or source.projection != null) return error.UnsupportedSharing;
                                        if (source.region != try sharingRegion(graph, allocator, &snapshots, operand.address_of)) return error.UnsupportedSharing;
                                        const property = update.output(value_ports.items, prefix, .reference_origin) orelse return error.UnsupportedSharing;
                                        try requireObservationAccess(allocator, source, update.operand, .address, &sites, &operations);
                                        try transitionSharing(allocator, source.region, update.operand, true, &sites, &operations);
                                        _ = pending_shares.remove(update.operand);
                                        try operations.append(allocator, .{
                                            .operation = .{ .observe = .{ .source = source, .destination = property.region, .mode = .share } },
                                            .diagnostic = try recordDiagnostic(allocator, &sites, update.operand, DiagnosticSite.read_backing_step),
                                        });
                                    } else if (update.field == null and operand == .virtualize) {
                                        const descriptor = graph.virtualizes.items[@intFromEnum(operand.virtualize)];
                                        const reference = try observeReference(allocator, graph, boundary.items, &snapshots, descriptor.value, update.operand, &sites, &operations);
                                        const property = update.output(value_ports.items, &.{}, .reference_origin) orelse return error.UnsupportedVirtual;
                                        try transportObservation(allocator, property.region, reference, update.operand, &sites, &operations);
                                        try captureRegions(allocator, graph, descriptor, value_ports.items, write_places.anchors, property.region, update.operand, &sites, &operations);
                                    } else {
                                        var pending_write: Instructions = .empty;
                                        defer pending_write.deinit(allocator);
                                        try evaluate.route(update, update.operand, &operations, &pending_write);
                                        if (block.action == .produce) {
                                            const use = block.action.produce;
                                            const saved = snapshots.values.getPtr(.{ .consumer = use.consumer, .expression = use.expression }) orelse return error.InvalidInterface;
                                            saved.rememberPlace(pending_write.items);
                                        }
                                        try commitSnapshot(allocator, &operations, pending_write.items);
                                    }
                                    if (update.binding) |binding| try commitPlaces(allocator, graph, write_places, binding, prefix, statement, &sites, &operations);
                                    if (update.field == null) if (update.binding) |binding| {
                                        if (lexicalBindingRegion(&snapshots, binding)) |region| {
                                            if (graph.node(statement).content == .binding_declaration) {
                                                try operations.appendSlice(allocator, &startLexicalStorage(region, graph.binding(binding).mutability != .constant));
                                                try operations.append(allocator, clearStorageCustody(region));
                                            } else {
                                                try operations.append(allocator, try placeGrant(allocator, &sites, statement, region, .write));
                                                try operations.append(allocator, .{ .operation = .{ .property = .{
                                                    .target = .{ .region = region, .kind = .generation },
                                                    .action = .fresh,
                                                } } });
                                            }
                                            try operations.append(allocator, booleanWrite(.{ .region = region, .kind = .occupancy }, true));
                                        }
                                    };
                                    try appendInstructions(allocator, edge_arena.allocator(), operations.items, edge.destination, &row.transitions);
                                    continue;
                                }
                                const value = graph.node(update.operand).content;
                                if (update.kind == .boolean and value != .binding_use and value != .bool_literal and target.kind == .local_control) {
                                    var reads: std.ArrayList(effect_instruction.Instruction) = .empty;
                                    defer reads.deinit(allocator);
                                    try evaluate.readPlain(update.operand, &reads);
                                    try appendDecision(allocator, edge_arena.allocator(), &reads, target, edge.destination, &row.transitions);
                                    continue;
                                }
                                if (update.kind == .initialization or (update.kind == .choice_tag and value == .choice_literal)) {
                                    var operations: std.ArrayList(effect_instruction.Instruction) = .empty;
                                    defer operations.deinit(allocator);
                                    try evaluate.readPlain(update.operand, &operations);
                                    const statement_node = graph.node(statement).content;
                                    if (statement_node == .binding_declaration and Property.isLexicalRegion(target.region) and target.kind == .occupancy) {
                                        const binding = graph.binding(statement_node.binding_declaration);
                                        try operations.appendSlice(allocator, &startLexicalStorage(target.region, binding.mutability != .constant));
                                        try operations.append(allocator, clearStorageCustody(target.region));
                                    } else if (target.kind == .occupancy) {
                                        try requireLocalGrant(allocator, &sites, &operations, statement, &snapshots, target.region, .write);
                                    }
                                    const bit = if (update.kind == .choice_tag)
                                        try choiceTag(graph, value.choice_literal.choice_type, value.choice_literal.variant)
                                    else
                                        true;
                                    try operations.append(allocator, .{ .operation = .{ .property = .{
                                        .target = target,
                                        .action = .{ .set = bit },
                                    } } });
                                    if (update.binding) |binding| try commitPlaces(allocator, graph, write_places, binding, update.field orelse &.{}, statement, &sites, &operations);
                                    try appendInstructions(allocator, edge_arena.allocator(), operations.items, edge.destination, &row.transitions);
                                    continue;
                                }
                                const operation: effect_instruction.Instruction.PropertyOperation =
                                    if (value == .binding_use and locals.contains(value.binding_use))
                                        .{ .target = target, .source = ports.items[locals.get(value.binding_use).?], .action = .copy }
                                    else if (update.kind == .choice_tag) choice: {
                                        if (value != .binding_use) return error.UnsupportedBody;
                                        const coordinate = choiceCoordinate(&locals, boundary.items, value.binding_use) orelse return error.UnsupportedBody;
                                        break :choice .{ .target = target, .source = ports.items[coordinate], .action = .copy };
                                    } else switch (try resolveControl(graph, input, update.operand)) {
                                        .literal => |boolean| .{ .target = target, .action = .{ .set = boolean } },
                                        .input => |ordinal| .{ .target = target, .source = .{ .region = @intCast(ordinal), .kind = .control }, .action = .copy },
                                    };
                                var operations: std.ArrayList(effect_instruction.Instruction) = .empty;
                                defer operations.deinit(allocator);
                                try accessValue(allocator, graph, boundary.items, &snapshots, update.operand, .read, &sites, &operations);
                                try operations.append(allocator, .{ .operation = .{ .property = operation } });
                                if (update.binding) |binding| try commitPlaces(allocator, graph, write_places, binding, update.field orelse &.{}, statement, &sites, &operations);
                                try appendInstructions(allocator, edge_arena.allocator(), operations.items, edge.destination, &row.transitions);
                                continue;
                            }
                            if (staticStore(graph, node)) |store| {
                                var operations: std.ArrayList(effect_instruction.Instruction) = .empty;
                                defer operations.deinit(allocator);
                                try evaluate.readPlain(store.value, &operations);
                                try requireModuleAccess(allocator, &operations, &sites, statement, store.binding, true);
                                try appendInstructions(allocator, edge_arena.allocator(), operations.items, edge.destination, &row.transitions);
                                continue;
                            }
                            if (storeOperand(graph, statement)) |store| {
                                var path: std.ArrayList(Projection) = .empty;
                                defer path.deinit(allocator);
                                const storage = try store.resolveTarget(graph, .{ .allocator = allocator, .reverse = &path });
                                if (storage == .direct and path.items.len != 0 and graph.node(storage.direct).content == .binding_use) {
                                    const binding = graph.node(storage.direct).content.binding_use;
                                    const ty = graph.node(store.value).ty orelse return error.UnsupportedBody;
                                    if (value_shape.isPlainValue(graph, ty) and lexicalBindingRegion(&snapshots, binding) == null) {
                                        var operations: std.ArrayList(effect_instruction.Instruction) = .empty;
                                        defer operations.deinit(allocator);
                                        std.mem.reverse(Projection, path.items);
                                        const partitioned = try accessPartition(allocator, graph, &snapshots, binding, path.items, statement, .write, &sites, &operations);
                                        const owner = ownerRegion(boundary.items, value_ports.items, binding);
                                        if (partitioned or owner != null) {
                                            if (partitioned) {
                                                if (graph.binding(binding).mutability == .constant) return error.UnsupportedProjection;
                                                try readPosition(allocator, ports.items[locals.get(binding) orelse return error.UnsupportedProjection], statement, &sites, &operations);
                                            } else try requireOwner(allocator, graph, boundary.items, value_ports.items, binding, owner.?, path.items, statement, .write, &sites, &operations);
                                            try evaluate.readPlain(store.value, &operations);
                                            // Changing address bits is equivalent to constructing
                                            // a raw pointer from a number. Forget just this leaf's
                                            // observation, never the backing or its other observers.
                                            var container = graph.binding(binding).ty;
                                            for (path.items, 0..) |step, depth| {
                                                if (step != .field or !value_shape.independentFields(graph, container)) return error.UnsupportedBody;
                                                const shape = value_shape.Value.fromType(graph, container);
                                                if (shape.observesStorage()) {
                                                    if (!shape.carries_address) return error.UnsupportedBody;
                                                    const leaf = findValuePort(value_ports.items, binding, path.items[0..depth], .reference_origin) orelse return error.UnsupportedBody;
                                                    try clearObservation(allocator, leaf.property.region, &operations);
                                                }
                                                container = value_shape.projectedType(graph, container, step) orelse return error.UnsupportedBody;
                                            }
                                            if (!value_shape.isPlainValue(graph, container)) return error.UnsupportedBody;
                                            if (partitioned) try commitPlaces(allocator, graph, .{ .positions = snapshots.local_places }, binding, path.items, statement, &sites, &operations);
                                            try appendInstructions(allocator, edge_arena.allocator(), operations.items, edge.destination, &row.transitions);
                                            continue;
                                        }
                                        std.mem.reverse(Projection, path.items);
                                    }
                                }
                                const projected = path.items.len != 0;
                                var operations: std.ArrayList(effect_instruction.Instruction) = .empty;
                                defer operations.deinit(allocator);
                                var selected_type: Graph.GlobalTypeId = undefined;
                                const reference: ReferenceOperand = switch (storage) {
                                    .indirect => |pointer_site| indirect: {
                                        const pointer = graph.semanticType(graph.node(pointer_site).ty orelse return error.UnsupportedBody);
                                        if (pointer != .pointer or pointer.pointer.mutability != .read_write) return error.UnsupportedBody;
                                        selected_type = pointer.pointer.child;
                                        try accessValue(allocator, graph, boundary.items, &snapshots, pointer_site, .read, &sites, &operations);
                                        break :indirect try resolveReference(graph, allocator, boundary.items, &snapshots, pointer_site, &.{});
                                    },
                                    .direct => |target| direct: {
                                        const root = graph.node(target).content;
                                        if (!projected or root != .binding_use) return error.UnsupportedBody;
                                        const binding = graph.binding(root.binding_use);
                                        if (binding.mutability == .constant or !value_shape.isPlainValue(graph, binding.ty)) return error.UnsupportedBody;
                                        selected_type = binding.ty;
                                        break :direct .current(lexicalBindingRegion(&snapshots, root.binding_use) orelse return error.UnsupportedBody);
                                    },
                                };
                                std.mem.reverse(Projection, path.items);
                                for (path.items) |projection| {
                                    // An indirect write cannot silently preserve a stored
                                    // observation after mutating its address representation.
                                    if (projection == .field and (!value_shape.independentFields(graph, selected_type) or
                                        value_shape.Value.fromType(graph, selected_type).observesStorage()))
                                        return error.UnsupportedBody;
                                    selected_type = value_shape.projectedType(graph, selected_type, projection) orelse return error.UnsupportedBody;
                                }
                                if (projected and !value_shape.isPlainValue(graph, selected_type)) return error.UnsupportedBody;
                                const layout = if (Property.isLexicalRegion(reference.region)) value_ports.items else boundary.items;
                                const root = Port.placeRoot(layout, reference.region);
                                // The same whole-place selection receives a copy or a
                                // linear transfer. Never install fields in a projected
                                // footprint or at the address of the reference itself.
                                const target: ?Port.View = if (!projected and valueFact(graph, selected_type) == null) selected_place: {
                                    const parent = root orelse return error.UnsupportedProjection;
                                    if (parent.property.kind != .generation or reference.originProperty() != null or reference.projection != null)
                                        return error.UnsupportedProjection;
                                    const pointee = value_shape.projectedType(graph, graph.binding(parent.binding).ty, .dereference) orelse return error.UnsupportedProjection;
                                    if (!@import("../global/types.zig").equal(graph, pointee, selected_type)) return error.UnsupportedProjection;
                                    break :selected_place Port.view(layout, parent.binding, &.{.dereference});
                                } else null;
                                const initialize = target != null and value_shape.transport(graph, selected_type).movesOwner();
                                var operands: Instructions = .empty;
                                defer operands.deinit(allocator);
                                var pending_write: Instructions = .empty;
                                defer pending_write.deinit(allocator);
                                if (initialize) {
                                    // The RHS already owns all transferred leaves.
                                    if (snapshots.evaluated(store.value) == null) return error.UnsupportedProjection;
                                } else {
                                    if (root) |parent|
                                        try requireIntact(.overwrite, allocator, graph, layout, null, parent.binding, path.items, statement, DiagnosticSite.write_occupancy_step, &sites, &operations);
                                    if (store.selection) |selection| {
                                        if (selection == .index)
                                            try evaluate.readPlain(selection.index, &operands);
                                    }
                                    if (target) |destination| {
                                        if (!value_shape.supportsRecordStore(graph, selected_type)) return error.UnsupportedProjection;
                                        try evaluate.assemble(destination, store.value, &operands, &pending_write);
                                        if (pending_write.items.len == 0) return error.UnsupportedProjection;
                                    } else try evaluate.readPlain(store.value, &operands);
                                }
                                try operations.append(allocator, try storageWrite(allocator, &sites, statement, reference, if (initialize) .initialize else if (projected) .projected else .whole, operands.items));
                                if (target) |destination| {
                                    if (initialize) {
                                        try evaluate.assemble(destination, store.value, &operations, &operations);
                                    } else {
                                        try commitSnapshot(allocator, &operations, pending_write.items);
                                        for (destination.layout) |leaf| {
                                            if (leaf.binding == destination.key and leaf.stored_observation)
                                                try reflectProjection(allocator, graph, boundary.items, leaf, &operations);
                                        }
                                    }
                                }
                                try appendInstructions(allocator, edge_arena.allocator(), operations.items, edge.destination, &row.transitions);
                                continue;
                            }
                            if (node == .binding_declaration) {
                                const local = node.binding_declaration;
                                const declaration = graph.binding(local);
                                if (declaration.initialization == null) {
                                    var operations: std.ArrayList(effect_instruction.Instruction) = .empty;
                                    defer operations.deinit(allocator);
                                    const use = uses.get(local) orelse Uses{};
                                    if (use.assigned and declaration.mutability == .constant)
                                        try operations.append(allocator, booleanWrite(try initializationGrant(local), true));
                                    if (ownerRegion(boundary.items, value_ports.items, local)) |region| {
                                        const owner = ownerPorts(region);
                                        try operations.append(allocator, .{ .operation = .{ .property = .{ .target = owner[0], .action = .clear_custody } } });
                                        try operations.append(allocator, booleanWrite(owner[1], false));
                                    } else if (lexicalBindingRegion(&snapshots, local)) |region| {
                                        // The frame holds write authority to initialize
                                        // empty storage. A constant still needs its
                                        // one-shot grant and cannot lend write access.
                                        try operations.appendSlice(allocator, &startLexicalStorage(region, true));
                                        try operations.append(allocator, booleanWrite(.{ .region = region, .kind = .occupancy }, false));
                                        try operations.append(allocator, clearStorageCustody(region));
                                    } else {
                                        const coordinate = locals.get(local) orelse return error.UnsupportedBody;
                                        if (valueFact(graph, declaration.ty) != .initialization or ports.items[coordinate].kind != .local_control)
                                            return error.UnsupportedBody;
                                        if (acquisitions.get(local)) |acquisition| {
                                            try appendAccessCheck(allocator, &sites, &operations, statement, DiagnosticSite.receipt_vacancy_step, .{
                                                .target = acquisition.receipt,
                                                .action = .{ .require_available = false },
                                            });
                                            try operations.append(allocator, booleanWrite(acquisition.outcome, false));
                                        }
                                        try operations.append(allocator, booleanWrite(ports.items[coordinate], false));
                                    }
                                    try appendInstructions(allocator, edge_arena.allocator(), operations.items, edge.destination, &row.transitions);
                                    continue;
                                }
                                const ty = graph.semanticType(declaration.ty);
                                if (ty == .builtin and ty.builtin == .Bool) {
                                    if (declaration.mutability != .constant or declaration.deferred_initialization)
                                        return error.UnsupportedBody;
                                    _ = try resolveControl(graph, input, declaration.initialization orelse return error.UnsupportedBody);
                                    break :blk &.{};
                                }
                            }
                            if (node == .abort_statement) {
                                row.transitions.appendAssumeCapacity(.{ .target = edge.destination, .accesses = &.{.{ .operation = .stop }} });
                                continue;
                            }
                            return error.UnsupportedBody;
                        },
                        .condition => |condition| blk: {
                            const expected = edge.outcome == .matched;
                            if (condition.choice_test) |test_info| {
                                const choice = graph.node(test_info.choice_value).content;
                                if (valueFact(graph, test_info.choice_type) == .choice_tag and
                                    (choice == .binding_use or snapshots.evaluated(test_info.choice_value) != null))
                                {
                                    const coordinate = if (snapshots.evaluated(test_info.choice_value)) |value| value.coordinate else choiceCoordinate(&locals, boundary.items, choice.binding_use) orelse return error.UnsupportedBody;
                                    const tag = try choiceTag(graph, test_info.choice_type, test_info.variant);
                                    const matches = expected == test_info.then_has_variant;
                                    var operations: std.ArrayList(effect_instruction.Instruction) = .empty;
                                    defer operations.deinit(allocator);
                                    try accessValue(allocator, graph, boundary.items, &snapshots, test_info.choice_value, .read, &sites, &operations);
                                    try operations.append(allocator, guardInstruction(ports.items[coordinate], matches == tag));
                                    try appendInstructions(allocator, edge_arena.allocator(), operations.items, edge.destination, &row.transitions);
                                    continue;
                                }
                            }
                            const value = graph.node(condition.expression).content;
                            if (condition.choice_test == null and value != .binding_use and value != .bool_literal) {
                                // Check every load, including the receiver of a field test.
                                // Without a control coordinate both successors remain possible.
                                var checks: std.ArrayList(effect_instruction.Instruction) = .empty;
                                defer checks.deinit(allocator);
                                try evaluate.readPlain(condition.expression, &checks);
                                if (acquisitionGuard(graph, condition.expression, &acquisitions)) |guard|
                                    try checks.append(allocator, guardInstruction(guard.outcome, guard.success == expected));
                                try appendInstructions(allocator, edge_arena.allocator(), checks.items, edge.destination, &row.transitions);
                                continue;
                            }
                            const local = if (value == .binding_use) locals.get(value.binding_use) else null;
                            const property = if (local) |coordinate| ports.items[coordinate] else control: {
                                switch (try resolveControl(graph, input, condition.expression)) {
                                    .literal => |boolean| if (boolean == expected) break :blk &.{} else continue,
                                    .input => |ordinal| break :control Property{ .region = @intCast(ordinal), .kind = .control },
                                }
                            };
                            break :blk try edge_arena.allocator().dupe(effect_instruction.Instruction, &.{guardInstruction(property, expected)});
                        },
                        .choice_value => |expression| blk: {
                            if (choiceOccupancy(graph, boundary.items, &snapshots, expression)) |occupied| {
                                const diagnostic = try recordDiagnostic(allocator, &sites, expression, DiagnosticSite.read_occupancy_step);
                                break :blk try edge_arena.allocator().dupe(effect_instruction.Instruction, &.{.{
                                    .operation = .{ .property = .{ .target = occupied, .action = .{ .require = true } } },
                                    .diagnostic = diagnostic,
                                }});
                            }
                            const selected = graph.node(expression).content;
                            if (selected == .binding_use and variantTag(boundary.items, value_ports.items, selected.binding_use, 0) != null)
                                break :blk &.{};
                            if (plainProjectedChoice(graph, expression)) {
                                // The runtime reads the discriminant from the
                                // current storage. Retain the read obligations
                                // and admit either tag on each evaluation.
                                var reads: std.ArrayList(effect_instruction.Instruction) = .empty;
                                defer reads.deinit(allocator);
                                try evaluate.readPlain(expression, &reads);
                                try appendInstructions(allocator, edge_arena.allocator(), reads.items, edge.destination, &row.transitions);
                                continue;
                            }
                            _ = try switchCoordinate(graph, expression, &locals, boundary.items);
                            break :blk &.{};
                        },
                        .select_variant => |arm| {
                            const ty = graph.node(arm.expression).ty orelse return error.UnsupportedBody;
                            const variants = @import("../global/types.zig").variants(graph, ty) orelse return error.UnsupportedBody;
                            const variant = @intFromEnum(arm.variant) - variants.start;
                            const selected = graph.node(arm.expression).content;
                            const capture = snapshots.evaluated(arm.expression);
                            const active = if (capture) |value|
                                value.leaf(&.{.{ .variant = variant }}, .variant_tag)
                            else if (selected == .binding_use)
                                variantTag(boundary.items, value_ports.items, selected.binding_use, variant)
                            else
                                null;
                            const matched = edge.outcome == .matched;
                            var operations: std.ArrayList(effect_instruction.Instruction) = .empty;
                            defer operations.deinit(allocator);
                            if (active) |predicate| {
                                try operations.append(allocator, guardInstruction(predicate, matched));
                            } else if (try choicePredicate(graph, arm.expression, &snapshots, &locals, boundary.items, ports.items)) |tag| {
                                try operations.append(allocator, guardInstruction(tag, matched == try choiceTag(graph, ty, arm.variant)));
                            }

                            const owner = choiceOwner(graph, boundary.items, &snapshots, arm.expression);
                            if (!matched) {
                                if (arm.propagate) |id| {
                                    if (results.len != 1) return error.UnsupportedBody;
                                    const propagation = graph.error_propagations.items[@intFromEnum(id)];
                                    // Propagating a reason may widen its type. Only
                                    // a state-free payload can be elided during
                                    // that conversion. Use the same empty leaves
                                    // as a literal with an inactive owner.
                                    const result_ty = propagation.propagated_errable_type;
                                    if (variants.len != 2 or !value_shape.isPlainValue(graph, propagation.error_payload_type) or
                                        !value_shape.isPlainValue(graph, propagation.propagated_error_payload_type) or
                                        @import("../global/types.zig").hasDestructor(graph, result_ty)) return error.UnsupportedBody;
                                    const result = Port.view(value_ports.items, results[0], &.{});
                                    const tag = try choiceTag(graph, result_ty, propagation.propagated_error_variant);
                                    try evaluate.selectVariant(result, @intFromBool(tag), arm.expression, &operations);
                                    if (result.get(&.{}, .value_occupied)) |occupied|
                                        try operations.append(allocator, booleanWrite(occupied.property, true));
                                    // A temporary error with plain payload has no
                                    // active custody. Projection still checks every
                                    // child and receipt before dropping the carrier.
                                    if (capture != null and owner != null)
                                        try vacate(allocator, &operations, ownerPorts(owner.?)[1]);
                                }
                            } else if (arm.payload_binding) |binding| {
                                const moving = arm.payload_mode == .move;
                                if (!moving and arm.payload_mode != .value) return error.UnsupportedBody;
                                const payload_ty = graph.binding(binding).ty;
                                const target = locals.get(binding) orelse return error.UnsupportedBody;
                                if (value_shape.transport(graph, payload_ty).carriesState()) {
                                    if (active == null) return error.UnsupportedBody;
                                    const prefix = [_]Projection{ .{ .variant = variant }, .{ .field = arm.payload_field orelse 0 } };
                                    const path = prefix[0 .. 1 + @as(usize, @intFromBool(arm.payload_field != null))];
                                    const to = Port.view(value_ports.items, binding, &.{});
                                    if (capture) |value| {
                                        try evaluate.extract(OperandPort.view(value.layout, arm.expression, path), to, moving, arm.expression, &operations);
                                    } else {
                                        const name = selected.binding_use;
                                        const layout = if (variantTag(boundary.items, &.{}, name, variant) != null) boundary.items else value_ports.items;
                                        try evaluate.extract(Port.view(layout, name, path), to, moving, arm.expression, &operations);
                                    }
                                } else {
                                    if (valueFact(graph, payload_ty) != .initialization) return error.UnsupportedBody;
                                    try operations.append(allocator, booleanWrite(ports.items[target], true));
                                }
                                if (moving and owner != null) {
                                    if (ownerRegion(boundary.items, value_ports.items, binding)) |region| {
                                        try operations.append(allocator, booleanWrite(ownerPorts(region)[1], true));
                                    } else if (value_shape.containsCustody(graph, payload_ty)) return error.UnsupportedBody;
                                    try clearOwner(allocator, &operations, ownerPorts(owner.?));
                                } else if (value_shape.containsCustody(graph, payload_ty)) {
                                    return error.UnsupportedBody;
                                } else if (moving) {
                                    // Moving a payload consumes the binding, not
                                    // its discriminant. A temporary has no next use.
                                    if (choiceOccupancy(graph, boundary.items, &snapshots, arm.expression)) |occupied| {
                                        try operations.append(allocator, booleanWrite(occupied, false));
                                    } else if (capture == null) return error.UnsupportedBody;
                                }
                            }
                            // The unused envelope of a call is private. Its
                            // custody and receipts must still be vacant on exit.
                            if (matched and capture != null and owner != null and arm.payload_mode != .move)
                                try vacate(allocator, &operations, ownerPorts(owner.?)[1]);
                            try appendInstructions(allocator, edge_arena.allocator(), operations.items, edge.destination, &row.transitions);
                            continue;
                        },
                    };
                    row.transitions.appendAssumeCapacity(.{ .accesses = accesses, .target = edge.destination });
                }
                for (row.transitions.items) |transition| {
                    if (transition.effect == null or transition.effect.?.has_normal_exit)
                        try pending.append(allocator, transition.target);
                }
            }
            // All storage roles are known before wiring the flow. Every
            // invalidation can reach a capture retained in a different role.
            const ranges = try domains.ranges();
            for (flow.blocks, rows, edges.items[0..flow.blocks.len]) |block, row, *outgoing| {
                if (row.transitions.items.len == 0) continue;
                const site = if (block.action == .statement) block.action.statement else null;
                const lowered = try edge_arena.allocator().alloc(EffectSummary.FlowEdge, row.transitions.items.len);
                outgoing.* = lowered;
                for (row.transitions.items, lowered) |*transition, *edge| {
                    edge.* = .{
                        .target = transition.target,
                        .effect = if (transition.effect) |*effect| effect else null,
                        .accesses = transition.accesses,
                        .call_transition = transition.call_transition,
                        .lifetimes = if (ranges.len != 0) .{
                            .ranges = ranges,
                            .diagnostic = try recordDiagnostic(allocator, &sites, site, DiagnosticSite.member_retained_step),
                        } else null,
                    };
                    try domains.connect(edge, transition.openings, site);
                }
            }
            // A nested address or a discarded result must never lose a transition.
            if (pending_shares.count() != 0) return error.UnsupportedSharing;
            var entry_operations: std.ArrayList(effect_instruction.Instruction) = .empty;
            defer entry_operations.deinit(allocator);
            for (ports.items[result_start..domain_start], result_start..) |property, coordinate| {
                // Inactive alternatives must publish a complete vacant region.
                // No output may depend on the caller's previous backing state.
                if (coordinate >= backing_start and coordinate < backing_end) {
                    const action: effect_instruction.Action = switch (property.kind) {
                        .generation => .fresh,
                        .acquisition_origin => .clear_receipt,
                        .custody => .clear_custody,
                        .authority, .read_authority, .occupancy, .backing_valid => .{ .set = false },
                        else => return error.InvalidInterface,
                    };
                    try entry_operations.append(allocator, .{ .operation = .{ .property = .{ .target = property, .action = action } } });
                    continue;
                }
                switch (property.kind) {
                    .reference_origin => if (Property.isLexicalRegion(property.region)) {
                        try entry_operations.append(allocator, .{
                            .operation = .{ .property = .{ .target = property, .action = .name_lexical_storage } },
                        });
                    },
                    .acquisition_receipt, .execution_receipt, .value_occupied, .value_custody => try entry_operations.append(allocator, vacantValue(property).?),
                    .custody => if (Property.isLexicalRegion(property.region))
                        try entry_operations.append(allocator, clearStorageCustody(property.region)),
                    .value_generation => try entry_operations.append(allocator, .{ .operation = .{ .property = .{ .target = property, .action = .fresh } } }),
                    // An early exit can leave a scope before a declaration
                    // opens its slot. A private, unopened slot has neither
                    // access nor a suspended loan from the caller.
                    .authority, .read_authority, .local_control => if (Property.isLexicalRegion(property.region))
                        try entry_operations.append(allocator, booleanWrite(property, false)),
                    else => {},
                }
            }
            for (value_ports.items[0..place_start]) |leaf| {
                const property = leaf.property;
                if (property.kind != .occupancy or !Property.isLexicalRegion(property.region)) continue;
                try entry_operations.append(allocator, booleanWrite(property, false));
                // Even a constant owner has exclusive disposal authority.
                // The mutability of a view only restricts its own use.
                try entry_operations.appendSlice(allocator, &startLexicalStorage(property.region, true));
            }
            for (local_places) |place| {
                if (place.property.kind == .value_occupied and std.mem.indexOfScalar(Graph.GlobalBindingId, input, place.binding) != null)
                    try entry_operations.append(allocator, booleanWrite(place.property, true));
            }
            for (input) |binding| {
                if (locals.get(binding)) |coordinate| {
                    const slot = ports.items[coordinate];
                    if (slot.kind == .local_control and valueFact(graph, graph.binding(binding).ty) == .initialization)
                        try entry_operations.append(allocator, booleanWrite(slot, true));
                }
                const region = lexicalBindingRegion(&snapshots, binding) orelse continue;
                try entry_operations.appendSlice(allocator, &startLexicalStorage(region, graph.binding(binding).mutability != .constant));
                try entry_operations.append(allocator, booleanWrite(.{ .region = region, .kind = .occupancy }, true));
            }
            // A normal exit joins fallthrough and explicit returns after cleanup.
            // Check the contract on that edge so a divergent path retains its
            // earlier violations without acquiring a publication obligation.
            var post: std.ArrayList(effect_instruction.Instruction) = .empty;
            defer post.deinit(allocator);
            const open_domains = try domains.frame(&entry_operations, &post);
            if (open_domains.len != 0 and (signature.flags.is_c_abi or ingress != null))
                return error.UnsupportedOpaquePayload;
            for (result_places) |place| {
                const region = place.property.region;
                const exposed = place.property.kind == .generation;
                try appendAccessCheck(allocator, &sites, &post, null, DiagnosticSite.result_required_step, booleanCheck(region, if (exposed) .occupancy else .value_occupied));
                if (exposed) {
                    try entry_operations.appendSlice(allocator, &startLexicalStorage(region, true));
                    try entry_operations.append(allocator, booleanWrite(.{ .region = region, .kind = .occupancy }, false));
                    try requireObservationAccess(allocator, .current(region), null, .address, &sites, &post);
                    try post.append(allocator, .{
                        .operation = .{ .end_storage_lifetime = .{ .region = region, .cause = .scope } },
                        .diagnostic = try recordDiagnostic(allocator, &sites, null, DiagnosticSite.execution_expiry_step),
                    });
                }
            }
            // All positions in the partition are now known occupied. Plain
            // result leaves publish that proof, including stores via a call.
            for (value_ports.items[0..result_count]) |leaf| {
                if (leaf.property.kind != .local_control) continue;
                if (coveringPlace(result_places, leaf.binding, leaf.projections) != null)
                    try post.append(allocator, booleanWrite(leaf.property, true));
            }
            if (output_slot) |slot| {
                try appendAccessCheck(allocator, &sites, &entry_operations, null, DiagnosticSite.output_vacancy_step, .{
                    .target = slot,
                    .action = .{ .require = false },
                });
                try appendAccessCheck(allocator, &sites, &post, null, DiagnosticSite.output_required_step, booleanCheck(slot.region, slot.kind));
            }
            var exit_edge: [1]EffectSummary.FlowEdge = undefined;
            const exit = if (post.items.len != 0) blk: {
                const terminal = edges.items.len;
                try edges.append(allocator, &.{});
                exit_edge[0] = .{ .target = terminal, .accesses = post.items };
                edges.items[flow.normal_exit] = &exit_edge;
                break :blk terminal;
            } else flow.normal_exit;
            const entry = [_]EffectSummary.FlowEdge{.{ .accesses = entry_operations.items, .target = flow.entry }};
            edges.items[flow.blocks.len] = &entry;
            var effects = try EffectSummary.closeFrame(allocator, ports.items, result_start + result_count, edges.items, flow.blocks.len, exit);
            errdefer effects.deinit(allocator);
            // Owner arguments are transferred into the callee. A
            // published normal return must account for their disposal.
            for (effects.effects.items) |*effect| {
                // Implicit cleanup becomes an identity only if closure
                // proved the slot vacant at every reachable activation.
                for (effect.checks.items) |check| {
                    if (check.origin) |origin| {
                        const diagnostic = sites.keys()[@intFromEnum(origin)];
                        if (diagnostic.deferred) |reason| {
                            self.failure = .{ .function = function, .site = diagnostic.operation };
                            return reason;
                        }
                    }
                }
                if (!effect.has_normal_exit) continue;
                for (boundary.items, 0..) |port, coordinate| {
                    if (port.property.kind == .execution_receipt and ingress != port.binding and !effect.exitHasNoReceipt(coordinate)) {
                        // Only a borrowed leaf can remain live in caller storage.
                        if (port.projections.len == 0 or port.projections[0] != .dereference or !effect.exitPreservesEntry(coordinate))
                            return error.UnsupportedExecution;
                    }
                    if (port.property.kind == .value_occupied and !effect.exitIsBooleanConstant(coordinate, false))
                        return error.UnsupportedBody;
                }
                // Projecting an expression out of the frame must not erase a
                // live owner, a child obligation or a pending one-use grant.
                var temporaries = snapshots.values.valueIterator();
                while (temporaries.next()) |value| {
                    for (value.layout, value.coordinate..) |leaf, coordinate| {
                        const kind = leaf.property.kind;
                        if (kind == .value_occupied and !effect.exitIsBooleanConstant(coordinate, false))
                            return error.UnsupportedBody;
                        if (kind.isCustody() and !try effect.exitProvesVacantCustody(allocator, coordinate, null))
                            return error.UnsupportedBody;
                        if (kind.isReceipt() and !effect.exitHasNoReceipt(coordinate))
                            return error.UnsupportedBody;
                    }
                }
                for (value_ports.items[result_count..place_start]) |leaf| {
                    if (leaf.property.kind != .occupancy) continue;
                    const coordinate = try propertyCoordinate(ports.items, leaf.property);
                    if (!effect.exitIsBooleanConstant(coordinate, false)) return error.UnsupportedBody;
                }
            }
            // Export a private region only through a returned owner that
            // observes it whenever custody survives. The address itself remains
            // copyable. The associated storage ports occur exactly once.
            var outputs: std.ArrayList(Port) = .empty;
            defer outputs.deinit(allocator);
            try outputs.appendSlice(allocator, value_ports.items[0..result_count]);
            // Inspect every backing independently. Discharging a private
            // allocation cannot hide the next live result. Projection checks
            // the dispositions of all omitted regions on every normal exit.
            var cursor_backing = backing_start;
            while (cursor_backing < backing_end) {
                const start = cursor_backing;
                const region = ports.items[start].region;
                while (cursor_backing < backing_end and ports.items[cursor_backing].region == region) cursor_backing += 1;
                const custody = for (ports.items[start..cursor_backing], start..) |property, index| {
                    if (property.kind == .custody) break index;
                } else return error.InvalidInterface;
                const owner = for (0..boundary.items.len + result_count) |ordinal| {
                    const observation = if (ordinal < boundary.items.len) ordinal else result_start + ordinal - boundary.items.len;
                    const leaf = if (ordinal < boundary.items.len) boundary.items[ordinal] else value_ports.items[ordinal - boundary.items.len];
                    if (leaf.property.kind != .reference_origin) continue;
                    // A borrowed slot can export fresh storage only as part of
                    // a replacement. A copied address is not an owning result.
                    const replacement = if (observation < result_start) field: {
                        if (!leaf.stored_observation) continue;
                        var depth = leaf.projections.len;
                        while (depth > 0) : (depth -= 1) {
                            if (findValuePort(boundary.items, leaf.binding, leaf.projections[0..depth], .value_custody)) |port|
                                break :field try propertyCoordinate(ports.items, port.property);
                        }
                        continue;
                    } else if (value_shape.transport(graph, graph.binding(leaf.binding).ty).movesOwner()) null else continue;
                    var reachable = false;
                    for (effects.effects.items) |*effect| {
                        const exposed = try effect.exitExposesBacking(allocator, custody, observation) orelse continue;
                        if (!exposed) break;
                        if (replacement) |field| if (!try effect.exitProvesFreshCustody(allocator, field, custody)) break;
                        reachable = true;
                    } else if (reachable) break leaf.binding;
                } else continue;
                for (ports.items[start..cursor_backing]) |property|
                    try outputs.append(allocator, .{ .binding = owner, .property = property });
            }
            var input_count = boundary.items.len;
            for (open_domains) |role| input_count += role.inputs();
            const published_ports = try allocator.alloc(Property, input_count + outputs.items.len);
            defer allocator.free(published_ports);
            @memcpy(published_ports[0..result_start], ports.items[0..result_start]);
            var cursor = result_start;
            for (domains.rows.items) |row| if (row.open) {
                @memcpy(published_ports[cursor..][0..OpenDomain.header], ports.items[row.start..][0..OpenDomain.header]);
                cursor += OpenDomain.header;
                for (row.parameters.items) |member| {
                    const source = ports.items[member.start..][0..member.width];
                    @memcpy(published_ports[cursor..][0..source.len], source);
                    cursor += source.len;
                }
            };
            std.debug.assert(cursor == input_count);
            for (outputs.items, published_ports[input_count..][0..outputs.items.len]) |output, *slot| slot.* = output.property;
            const framed = try allocator.alloc(EffectSummary.BoundaryOutput, boundary.items.len);
            defer allocator.free(framed);
            var project = input_count != ports.items.len or open_domains.len != 0;
            for (boundary.items, framed) |port, *slot| {
                slot.* = .publish;
                if (port.projections.len == 0) continue;
                // A temporary view has no slot to update. Virtual model
                // conformance also requires preserving the captured slot.
                // Keep its entry snapshot for checks, never write back a
                // generation simplified under a successful dispatch guard.
                if (port.property.kind == .generation_snapshot and (!port.stored_observation or port.receiver_role != null)) {
                    slot.* = .private_snapshot;
                } else if (signature.flags.is_deinit and port.projections[0] == .dereference) {
                    // Destroying the receiver may empty its children or
                    // retire owned storage. It must frame borrowed referents,
                    // including conditional aliases of an indirect write.
                    if (!try retiredWithOwner(graph, port))
                        slot.* = .{ .preserve = try recordDiagnostic(allocator, &sites, null, DiagnosticSite.separation_step) };
                }
                project = project or slot.* != .publish;
            }
            if (project) {
                const projected = effects.projectBoundary(allocator, published_ports, input_count, framed) catch |err| switch (err) {
                    error.ObservableInput => return error.UnsupportedCleanup,
                    error.OutstandingAcquisitionReceipt => return error.UnsupportedAcquisition,
                    error.OutstandingExecution => return error.UnsupportedExecution,
                    else => return err,
                };
                effects.deinit(allocator);
                effects = projected;
            }
            // Reduce the published boundary once, before any caller binds
            // it. Projected fields and observation bundles retain only
            // what the effect uses. Explicit results keep their coordinates.
            if (effects.effects.items.len == 0) {
                try effects.retainInvocation(allocator, published_ports);
            } else reduce: {
                for (boundary.items) |port| {
                    if (port.projections.len != 0 or port.property.kind == .reference_origin) break;
                } else if (open_domains.len == 0) break :reduce;
                var observed = try std.DynamicBitSetUnmanaged.initEmpty(allocator, published_ports.len);
                defer observed.deinit(allocator);
                try effects.includeObservedPorts(allocator, &observed);
                for (open_domains) |role| if (role.selector) |key| {
                    observed.set(try propertyCoordinate(published_ports, key));
                };
                var addressed_regions: std.AutoHashMapUnmanaged(u32, void) = .empty;
                defer addressed_regions.deinit(allocator);
                var observation_regions: std.AutoHashMapUnmanaged(u32, void) = .empty;
                defer observation_regions.deinit(allocator);
                for (boundary.items, 0..) |port, coordinate| {
                    if (port.property.kind == .reference_origin)
                        try observation_regions.put(allocator, port.property.region, {});
                    if (port.property.kind.followsStorageAlias() and observed.isSet(coordinate))
                        try addressed_regions.put(allocator, port.property.region, {});
                }
                var retained: std.ArrayList(Property) = .empty;
                defer retained.deinit(allocator);
                var kept: usize = 0;
                for (boundary.items, 0..) |port, coordinate| {
                    // Storage-relative requirements need a substitution key even
                    // when the generation value reduced out of all predicates.
                    if (port.property.kind == .generation and addressed_regions.contains(port.property.region)) observed.set(coordinate);
                    if ((port.projections.len != 0 or observation_regions.contains(port.property.region)) and !observed.isSet(coordinate)) continue;
                    try retained.append(allocator, port.property);
                    boundary.items[kept] = port;
                    kept += 1;
                }
                // Project whole tuples independently. A member taken after
                // exhaustion, or a fresh selection after restoring a cut,
                // need not reserve another input in the exported summary.
                cursor = boundary.items.len;
                for (open_domains) |*role| {
                    const root = cursor + OpenDomain.witnesses;
                    try retained.appendSlice(allocator, published_ports[cursor..][0..OpenDomain.header]);
                    cursor += OpenDomain.header;
                    const width = role.incoming.len;
                    var count: usize = 0;
                    for (0..role.count) |_| {
                        for (cursor..cursor + width) |index| {
                            if (!observed.isSet(index)) continue;
                            try retained.appendSlice(allocator, published_ports[cursor..][0..width]);
                            count += 1;
                            break;
                        }
                        cursor += width;
                    }
                    role.count = count;
                    if (count == 0) {
                        role.incoming = &.{};
                        for (effects.effects.items) |*effect| {
                            if (effect.has_normal_exit and !effect.exitForwardsEntry(root) and effect.outputs.items[root] != .no) break;
                        } else role.payload = null;
                    }
                }
                if (retained.items.len == input_count) break :reduce;
                try retained.appendSlice(allocator, published_ports[input_count..]);
                const reduced = try effects.projectUnusedInputs(allocator, retained.items);
                effects.deinit(allocator);
                effects = reduced;
                boundary.shrinkRetainingCapacity(kept);
            }
            try effects.factorResults(allocator, outputs.items.len);
            const inputs = try boundary.toOwnedSlice(allocator);
            errdefer allocator.free(inputs);
            const published = try outputs.toOwnedSlice(allocator);
            errdefer allocator.free(published);
            const diagnostics = try compactDiagnostics(allocator, effects.effects.items, sites.keys());
            // A checked primitive still reports its obligations at the
            // operation in user code, just like a primitive without a body.
            if (signature.safety_primitive != .none) for (diagnostics) |*site| {
                site.operation = null;
                site.call = null;
            };
            return .{
                .effects = effects,
                .diagnostic_sites = diagnostics,
                .open_domains = open_domains,
                .worker = if (ingress) |binding| .{
                    .input = value_shape.describe(graph, graph.binding(binding).ty).reference.child,
                    .output = output_type,
                } else null,
                .inputs = inputs,
                .paths = paths,
                .results = results,
                .outputs = published,
            };
        }

        /// Evaluate the callback on a separate branch of the lend effect.
        /// Its private buffers are fresh. Captures instead use the packet's
        /// exact entry paths, including their original observation versions.
        pub fn checkWorker(self: *Publisher, lend: *const FunctionEffects, worker: *const FunctionEffects, submit: ?struct {
            operations: *std.ArrayList(effect_instruction.Instruction),
            diagnostics: DiagnosticProjection,
        }) !?DiagnosticSite {
            const allocator = self.allocator;
            if (worker.worker == null or worker.outputs.len != 0 or lend.effects.effects.items.len != 1)
                return error.UnsupportedExecution;
            const loan = &lend.effects.effects.items[0];
            const receipt = for (lend.outputs) |port| {
                if (port.property.kind == .execution_receipt) break port.property;
            } else return error.InvalidInterface;
            const ingress = for (worker.inputs) |port| {
                if (port.property.kind == .execution_receipt) break port.binding;
            } else return error.InvalidInterface;

            var arena = std.heap.ArenaAllocator.init(allocator);
            defer arena.deinit();
            const scratch = arena.allocator();
            const buffers = [_]u32{ Property.lexicalRegion(0), Property.lexicalRegion(1) };
            const ports = try std.mem.concat(scratch, Property, &.{ loan.ports, &referentPorts(buffers[0]), &referentPorts(buffers[1]) });
            const binding = try scratch.alloc(u32, worker.inputs.len);
            for (worker.inputs, binding) |formal, *index| {
                const kind = formal.property.kind;
                const actual = if (kind == .execution_receipt) receipt else if (formal.projections.len == 0)
                    Property{ .kind = kind, .region = buffers[@intFromBool(formal.binding != ingress)] }
                else capture: {
                    if (formal.binding != ingress) return error.UnsupportedExecution;
                    const leaf = findValuePort(lend.inputs, lend.inputs[0].binding, formal.projections, kind) orelse return error.UnsupportedExecution;
                    break :capture leaf.property;
                };
                index.* = try propertyCoordinate(ports, actual);
            }

            // Lend requirements remain on the submitter. Keep them separate
            // from any new obligation that survives callback composition.
            const Prior = struct {
                const origin: DiagnosticId = @enumFromInt(std.math.maxInt(u32));
                fn resolve(_: *anyopaque, _: std.mem.Allocator, _: DiagnosticId) !DiagnosticId {
                    return origin;
                }
            };
            const identity = try scratch.alloc(u32, loan.ports.len);
            for (identity, 0..) |*slot, i| slot.* = @intCast(i);
            var prior = try loan.composeBound(allocator, ports, identity, null, .{ .context = &arena, .resolve = Prior.resolve });
            defer prior.deinit(allocator);
            var grants: std.ArrayList(effect_instruction.Instruction) = .empty;
            for (buffers, 0..) |region, i| {
                try grants.appendSlice(scratch, &startLexicalStorage(region, true));
                try grants.append(scratch, clearStorageCustody(region));
                try grants.append(scratch, booleanWrite(.{ .region = region, .kind = .occupancy }, i == 0));
                try grants.append(scratch, .{ .operation = .{ .property = .{
                    .target = .{ .region = region, .kind = .generation_snapshot },
                    .source = .{ .region = region, .kind = .generation },
                    .action = .copy,
                } } });
            }
            const mismatch: DiagnosticId = @enumFromInt(worker.diagnostic_sites.len);
            try grants.append(scratch, try packetLoan(self.graph, scratch, lend.inputs, receipt, mismatch, .enter_worker));
            var entry = try prior.thenInstructions(allocator, grants.items);
            defer entry.deinit(allocator);
            for (worker.effects.effects.items) |*alternative| {
                var bound = try entry.thenBound(allocator, alternative, binding);
                defer bound.deinit(allocator);
                for (bound.checks.items) |check| {
                    const origin = check.origin orelse return error.UnsupportedExecution;
                    if (origin == Prior.origin) continue;
                    if (origin == mismatch) return error.UnsupportedExecution;
                    const failure = worker.diagnostic_sites[@intFromEnum(origin)];
                    // Only direct predicates on shared entry cells can cross
                    // this boundary. Private buffers and guards stay local.
                    const requirement = bound.entryRequirement(check) orelse return failure;
                    if (requirement.property.kind != .occupancy) return failure;
                    for (lend.inputs) |input| {
                        if (input.projections.len != 0 and std.meta.eql(input.property, requirement.property)) break;
                    } else return failure;
                    if (submit) |destination| {
                        var diagnostics = destination.diagnostics;
                        try destination.operations.append(allocator, .{
                            .operation = .{ .property = .{ .target = requirement.property, .action = .{ .require = requirement.expected } } },
                            .diagnostic = try DiagnosticProjection.resolve(&diagnostics, allocator, origin),
                        });
                    }
                }
            }
            return null;
        }

        // Logical native arguments must remain live, initialized and
        // authorized even though they are absent from the physical ABI.
        fn requireCapability(allocator: std.mem.Allocator, region: u32, sites: *Sites, operations: *std.ArrayList(effect_instruction.Instruction)) !void {
            const source: ReferenceOperand = .{ .region = region, .observation = .{ .region = region, .kind = .generation_snapshot } };
            try requireLiveObservation(allocator, source, null, sites, operations);
            for ([_]Property.Kind{ .occupancy, .authority }, [_]u32{ DiagnosticSite.read_occupancy_step, DiagnosticSite.write_authority_step }) |kind, step| {
                try appendAccessCheck(allocator, sites, operations, null, step, .{ .target = .{ .region = region, .kind = kind }, .action = .authorize });
            }
        }

        fn foreignFlow(self: *Publisher, signature: Graph.Function, input: []const Graph.GlobalBindingId, results: []const Graph.GlobalBindingId) !FunctionEffects {
            const graph = self.graph;
            const allocator = self.allocator;
            if (signature.body != null or signature.flags.has_declared_body or signature.flags.is_c_function_pointer or
                signature.flags.is_once or !signature.flags.has_foreign_capability or input.len == 0)
                return error.UnsupportedForeign;
            const access = signature.declared_access orelse return error.UnsupportedForeign;
            if (access.len != 0) return error.UnsupportedForeign;
            for (input[0 .. input.len - 1]) |binding| {
                if (!plainScalar(graph, graph.binding(binding).ty)) return error.UnsupportedForeign;
            }
            for (results) |binding| {
                // A by-value result may also be a plain C record. Only
                // initialization crosses the boundary. Do not lift an
                // address, a callback or a choice tag from opaque bytes.
                const ty = graph.binding(binding).ty;
                if (valueFact(graph, ty) != .initialization or !value_shape.isPlainValue(graph, ty)) return error.UnsupportedForeign;
            }

            var ports: std.ArrayList(Property) = .empty;
            defer ports.deinit(allocator);
            try appendStoragePorts(allocator, &ports, 0, .lexical);
            const inputs = try allocator.alloc(Port, ports.items.len);
            errdefer allocator.free(inputs);
            for (inputs, ports.items) |*port, property|
                port.* = .{ .binding = input[input.len - 1], .property = property };
            const outputs = try allocator.alloc(Port, results.len);
            errdefer allocator.free(outputs);

            var sites: Sites = .empty;
            defer sites.deinit(allocator);
            var operations: std.ArrayList(effect_instruction.Instruction) = .empty;
            defer operations.deinit(allocator);
            try requireCapability(allocator, 0, &sites, &operations);
            for (results, outputs) |binding, *port| {
                const property: Property = .{ .region = @intFromEnum(binding), .kind = .local_control };
                port.* = .{ .binding = binding, .property = property };
                try ports.append(allocator, property);
                try operations.append(allocator, booleanWrite(property, true));
            }
            return publishInstructions(allocator, ports.items, inputs, results, outputs, .init(allocator), sites.keys(), operations.items);
        }

        fn publishInstructions(allocator: std.mem.Allocator, ports: []const Property, inputs: []const Port, results: []const Graph.GlobalBindingId, outputs: []const Port, paths: std.heap.ArenaAllocator, sites: []const DiagnosticSite, operations: []const effect_instruction.Instruction) !FunctionEffects {
            var stream: effect_instruction.Instruction.Cursor = .{ .remaining = operations };
            var effect = try EffectSummary.publishInstructions(allocator, ports, &stream);
            errdefer effect.deinit(allocator);
            var effects: EffectSummary.Closure = .{};
            try effects.effects.ensureUnusedCapacity(allocator, 1);
            errdefer effects.effects.deinit(allocator);
            const diagnostic_sites = try allocator.dupe(DiagnosticSite, sites);
            effects.effects.appendAssumeCapacity(effect);
            return .{
                .effects = effects,
                .diagnostic_sites = diagnostic_sites,
                .inputs = inputs,
                .paths = paths,
                .results = results,
                .outputs = outputs,
            };
        }

        // A literal-initialized module scalar is occupied throughout execution.
        // This permits direct value access only. Its address has no lexical
        // region and cannot be passed as a reference. Mutable accesses
        // still require a grant from the execution consuming the summary.
        fn staticScalar(graph: *const Graph.GlobalSemanticGraph, id: Graph.GlobalBindingId) bool {
            const binding = graph.binding(id);
            if (binding.deferred_initialization or !plainScalar(graph, binding.ty)) return false;
            const initializer = binding.initialization orelse return false;
            return switch (graph.node(initializer).content) {
                .int_literal, .float_literal, .char_literal => graph.isModuleBinding(id),
                else => false,
            };
        }

        fn requireModuleAccess(allocator: std.mem.Allocator, operations: *std.ArrayList(effect_instruction.Instruction), sites: *Sites, site: Site, binding: Graph.GlobalBindingId, write: bool) !void {
            try operations.append(allocator, .{
                .operation = .{ .require_entry = .{ .region = @intFromEnum(binding), .kind = if (write) .authority else .read_authority } },
                .diagnostic = try recordDiagnostic(allocator, sites, site, if (write) DiagnosticSite.write_authority_step else DiagnosticSite.read_authority_step),
            });
        }

        fn staticStore(graph: *const Graph.GlobalSemanticGraph, node: @FieldType(Graph.Node, "content")) ?struct { binding: Graph.GlobalBindingId, value: Site } {
            const binding = switch (node) {
                .assignment => |write| write.binding,
                .pointer_assignment => |write| blk: {
                    const address = graph.node(write.pointer).content;
                    if (address != .address_of) return null;
                    const place = graph.node(address.address_of).content;
                    if (place != .binding_use) return null;
                    break :blk place.binding_use;
                },
                else => return null,
            };
            if (graph.binding(binding).mutability != .variable or !staticScalar(graph, binding)) return null;
            return .{ .binding = binding, .value = if (node == .assignment) node.assignment.value else node.pointer_assignment.value };
        }

        fn plainScalar(graph: *const Graph.GlobalSemanticGraph, ty: Graph.GlobalTypeId) bool {
            return value_shape.describe(graph, ty) == .scalar and valueFact(graph, ty) == .initialization;
        }

        // A selected destructor has the same receiver and effects whether
        // invoked explicitly or by lexical cleanup. Only activation differs.
        const Cleanup = struct {
            target: union(enum) { automatic: Graph.GlobalBindingId, explicit: Site },
            deinit_fn: ?Graph.GlobalFunctionId,
            input: ?Site,
            self_field_index: u32 = 0,
            allow_untracked_complete: bool = false,
        };

        fn cleanupAt(graph: *const Graph.GlobalSemanticGraph, site: Site) !?Cleanup {
            const node = graph.node(site).content;
            if (node == .auto_deinit_binding) {
                const plan = graph.auto_deinits.items[@intFromEnum(node.auto_deinit_binding)];
                if (plan.storage == .projected and graph.node(plan.storage.projected.target).content != .binding_use) return error.UnsupportedCleanup;
                return .{
                    .target = .{ .automatic = plan.ownerBinding() orelse return error.UnsupportedCleanup },
                    .deinit_fn = plan.deinit_fn,
                    .input = plan.input,
                    .self_field_index = plan.self_field_index,
                    .allow_untracked_complete = plan.allow_untracked_complete,
                };
            }
            if (node != .function_call) return null;
            const call = node.function_call;
            const function = graph.function(call.callee);
            if (!function.flags.is_deinit) return null;
            if (call.callee_value != null or function.input.len != 1) return error.UnsupportedCleanup;
            const arguments = try selectedCallArguments(graph, call.input, function.input);
            return .{ .target = .{ .explicit = arguments[0].value }, .deinit_fn = call.callee, .input = call.input };
        }

        fn cleanupPublication(self: *Publisher, cleanup: Cleanup, failure_site: *DiagnosticSite) !?*const FunctionEffects {
            const callee = cleanup.deinit_fn orelse return null;
            // A tracked whole owner is either complete or vacant. With a
            // destructor, field plans only run for partially occupied storage,
            // which whole-value transitions cannot produce.
            if (cleanup.self_field_index != 0 or cleanup.input == null) return null;
            const graph = self.graph;
            const function = graph.function(callee);
            if (!function.flags.is_deinit or function.input.len != 1 or function.output.len != 0 or function.safety_primitive != .none) return null;
            const arguments = selectedCallArguments(graph, cleanup.input.?, function.input) catch return null;
            if (arguments.len != 1) return null;
            const prior_failure = self.failure;
            const publication = self.inferFlow(callee) catch |err| {
                if (unsupportedFlow(err)) |reason| {
                    if (reason != error.UnsupportedBody) failure_site.deferred = reason;
                    if (self.failure) |failure| failure_site.operation = failure.site orelse failure_site.operation;
                    self.failure = prior_failure;
                    return null;
                }
                return err;
            };
            const effects = publication.effects.effects.items;
            if (effects.len == 1 and effects[0].identity) return publication;
            if (publication.outputs.len != 0) return null;
            const receiver = graph.binding_refs.items[function.input_bindings.start];
            for (publication.inputs) |port| {
                if (port.binding != receiver) return null;
                if (port.projections.len == 0) {
                    if (port.property.region != 0) return null;
                } else if (port.projections[0] != .dereference) return null;
            }
            return publication;
        }

        fn capturedGeneration(graph: *const Graph.GlobalSemanticGraph, write: Site) !Property {
            return .{ .region = try privateBacking(graph, write), .kind = .generation_snapshot };
        }

        fn privateBacking(graph: *const Graph.GlobalSemanticGraph, site: Site) !u32 {
            return Property.lexicalRegion(std.math.cast(u31, graph.bindings.items.len + @as(usize, @intFromEnum(site))) orelse return error.GraphTooLarge);
        }

        // A region owns the storage state. The establishing parent is a
        // bound of its observation, never a second reference slot on it.
        fn appendStoragePorts(allocator: std.mem.Allocator, ports: *std.ArrayList(Property), region: u32, storage: enum { lexical, acquired }) !void {
            const extra: Property.Kind = switch (storage) {
                .lexical => .generation_snapshot,
                .acquired => .acquisition_origin,
            };
            try ports.appendSlice(allocator, &semantics.regionPorts(region));
            for ([_]Property.Kind{ extra, .read_authority, .backing_valid }) |kind|
                try ports.append(allocator, .{ .region = region, .kind = kind });
        }

        fn lexicalBindingRegion(snapshots: *const Snapshots, binding: Graph.GlobalBindingId) ?u32 {
            const region = (snapshots.coordinates.get(binding) orelse return null).region;
            return if (Property.isLexicalRegion(region)) region else null;
        }

        fn startLexicalStorage(region: u32, writable: bool) [1]effect_instruction.Instruction {
            return .{.{ .operation = .{ .open_lexical_storage = .{ .region = region, .writable = writable } } }};
        }

        fn clearStorageCustody(region: u32) effect_instruction.Instruction {
            return .{ .operation = .{ .property = .{ .target = .{ .region = region, .kind = .custody }, .action = .clear_custody } } };
        }

        // Only a new empty declaration grants first initialization. Moving
        // or destroying a value can vacate its slot without restoring this
        // grant. Private lexical controls never cross the call boundary.
        fn initializationGrant(binding: Graph.GlobalBindingId) !Property {
            return .{
                .region = Property.lexicalRegion(std.math.cast(u31, @intFromEnum(binding)) orelse return error.GraphTooLarge),
                .kind = .local_control,
            };
        }

        fn booleanWrite(property: Property, value: bool) effect_instruction.Instruction {
            return .{ .operation = .{ .property = .{ .target = property, .action = .{ .set = value } } } };
        }

        // Only for fresh, private coordinates. Installing a result in
        // existing storage must prove vacancy instead of clearing it.
        fn vacantValue(property: Property) ?effect_instruction.Instruction {
            const action: effect_instruction.Action = switch (property.kind) {
                .acquisition_receipt, .execution_receipt => .clear_receipt,
                .value_custody => .clear_custody,
                .value_occupied => .{ .set = false },
                else => return null,
            };
            return .{ .operation = .{ .property = .{ .target = property, .action = action } } };
        }

        // A contents boundary transports a borrowed value without
        // traversing the references stored inside it.
        const ReferenceBoundary = union(enum) { input, through: []const Projection, contents, lend, result, detached, local };

        // A subtree loses its contents and field versions together.
        // References stored inside it do not own their referents.
        fn retireSubtree(allocator: std.mem.Allocator, inputs: []const Port, values: []const Port, binding: Graph.GlobalBindingId, prefix: []const Projection, operations: *std.ArrayList(effect_instruction.Instruction), disposal: DiagnosticId) !void {
            for ([_][]const Port{ inputs, values }) |layout| {
                const subtree = Port.view(layout, binding, prefix);
                for (layout) |port| {
                    _ = subtree.contained(port) orelse continue;
                    // Destruction of the carrier is not synchronization.
                    // Check the actual leaf after the destructor has returned,
                    // under precisely the same guards as its retirement.
                    if (port.property.kind == .execution_receipt) {
                        try operations.appendSlice(allocator, &.{
                            .{ .operation = .{ .property = .{ .target = port.property, .action = .{ .require_available = false } } }, .diagnostic = disposal },
                            .{ .operation = .{ .property = .{ .target = port.property, .action = .clear_receipt } } },
                        });
                    }
                    if (port.projections.len == 0) continue;
                    switch (port.property.kind) {
                        .reference_origin => for (referencePorts(port.property.region)[0..2]) |property| {
                            try operations.append(allocator, .{ .operation = .{ .property = .{ .target = property, .action = .clear_observation } } });
                        },
                        // Discarding an unspent acquisition ends permission
                        // to establish storage. It never frees physical bytes
                        // or discharges a live region or a pending execution.
                        .acquisition_receipt => try operations.append(allocator, .{
                            .operation = .{ .property = .{ .target = port.property, .action = .clear_receipt } },
                        }),
                        .value_custody => {
                            try operations.append(allocator, .{ .operation = .{ .property = .{ .target = port.property, .action = .clear_custody } } });
                            try operations.append(allocator, .{ .operation = .{ .property = .{ .target = fieldVersion(port.property.region), .action = .fresh } } });
                        },
                        else => {},
                    }
                }
            }
        }

        fn checkSelection(allocator: std.mem.Allocator, slot: Snapshots.Slot, site: Site, sites: *Sites, operations: *std.ArrayList(effect_instruction.Instruction)) !void {
            const field = slot.selection.?.owner orelse return;
            // The ordinary access validates the saved versions. When a
            // typed path also names the target, require that position.
            try appendAccessCheck(allocator, sites, operations, site, DiagnosticSite.read_generation_step, .{
                .target = .{ .region = slot.region, .kind = .reference_origin },
                .other = fieldVersion(field.region),
                .action = .require_location,
            });
        }

        fn fieldVersion(region: u32) Property {
            return .{ .region = region, .kind = .value_generation };
        }

        fn storageOwnerPorts(region: u32) [2]Property {
            return .{ .{ .region = region, .kind = .custody }, .{ .region = region, .kind = .occupancy } };
        }

        fn ownerPorts(region: u32) [2]Property {
            if (Property.isLexicalRegion(region)) return storageOwnerPorts(region);
            return .{ .{ .region = region, .kind = .value_custody }, .{ .region = region, .kind = .value_occupied } };
        }

        // A move vacates the position before the destination is built.
        // Custody remains available to the structural transfer until commit.
        fn vacate(allocator: std.mem.Allocator, operations: *std.ArrayList(effect_instruction.Instruction), occupancy: Property) !void {
            try operations.append(allocator, booleanWrite(occupancy, false));
            if (occupancy.kind == .occupancy)
                try operations.append(allocator, semantics.retireObservation(occupancy.region));
        }

        fn clearOwner(allocator: std.mem.Allocator, operations: *std.ArrayList(effect_instruction.Instruction), owner: [2]Property) !void {
            try operations.append(allocator, .{ .operation = .{ .property = .{ .target = owner[0], .action = .clear_custody } } });
            try vacate(allocator, operations, owner[1]);
        }

        // A write changes the corresponding field in every alias of the
        // container. Two independent containers can hold the same address.
        // Keep the predicate on their roots until the caller binds them.
        fn reflectProjection(allocator: std.mem.Allocator, graph: *const Graph.GlobalSemanticGraph, layout: []const Port, leaf: Port, operations: *std.ArrayList(effect_instruction.Instruction)) !void {
            const binding = leaf.binding;
            const ty = value_shape.projectedType(graph, graph.binding(binding).ty, .dereference) orelse return error.UnsupportedProjection;
            if (!value_shape.supportsRecordStore(graph, ty)) return;
            const root = findValuePort(layout, binding, &.{}, .generation) orelse return error.UnsupportedProjection;
            for (layout) |other| {
                if (other.binding == binding or other.projections.len != 0 or other.property.kind != .generation) continue;
                const child = value_shape.projectedType(graph, graph.binding(other.binding).ty, .dereference) orelse continue;
                if (!@import("../global/types.zig").equal(graph, ty, child)) continue;
                const target = findValuePort(layout, other.binding, leaf.projections, leaf.property.kind) orelse return error.UnsupportedProjection;
                if (!target.stored_observation) return error.UnsupportedProjection;
                try operations.append(allocator, .{ .operation = .{ .reflect_projection = .{
                    .containers = .{ root.property, other.property },
                    .source = leaf.property,
                    .target = target.property,
                } } });
            }
        }

        fn transferPlaces(graph: *const Graph.GlobalSemanticGraph, allocator: std.mem.Allocator, layout: []const Port, source: Graph.GlobalBindingId, destination: Graph.GlobalBindingId, operations: *std.ArrayList(effect_instruction.Instruction)) !void {
            var regions: [2]u32 = undefined;
            var observations: [2]Property = undefined;
            for ([_]Graph.GlobalBindingId{ source, destination }, &regions, &observations) |binding, *region, *observation| {
                const port = findValuePort(layout, binding, &.{}, .generation) orelse return error.UnsupportedProjection;
                region.* = port.property.region;
                observation.* = .{ .region = region.*, .kind = .generation_snapshot };
            }
            const child = value_shape.projectedType(graph, graph.binding(source).ty, .dereference) orelse return error.UnsupportedProjection;
            const recipe = semantics.observedRelocation(regions, observations, value_shape.containsCustody(graph, child));
            try operations.appendSlice(allocator, recipe.storage[0..recipe.len]);
            try transferEvaluated(allocator, Port.view(layout, source, &.{.dereference}), Port.view(layout, destination, &.{.dereference}), .{
                .source = @enumFromInt(semantics.source_occupancy_step),
                .destination = @enumFromInt(semantics.destination_occupancy_step),
            }, operations);
        }

        fn conditionalMember(path: []const Projection) bool {
            for (path) |step| if (step == .variant) return true;
            return false;
        }

        const Transfer = struct {
            source: DiagnosticId,
            destination: DiagnosticId,
            // A storage transition (including an indirect commit) may
            // already have moved the root. A selected place can also yield
            // a token without an independent occupancy bit, as for a field.
            carrier: union(enum) { storage, token: Property, value, copy } = .storage,
        };

        fn transferEvaluated(
            allocator: std.mem.Allocator,
            source: anytype,
            destination: anytype,
            transfer: Transfer,
            operations: *std.ArrayList(effect_instruction.Instruction),
        ) !void {
            const custody = switch (transfer.carrier) {
                .value => source.property(&.{}, .value_custody),
                .token => |token| token,
                .copy, .storage => null,
            };
            if (transfer.carrier == .value) {
                const from = source.property(&.{}, .value_occupied) orelse return error.InvalidInterface;
                try operations.append(allocator, .{
                    .operation = .{ .property = .{ .target = from, .action = .{ .require = true } } },
                    .diagnostic = transfer.source,
                });
                try vacate(allocator, operations, from);
                // Fields are initialized within an already vacant envelope.
                // Its occupancy changes only when construction finishes.
                if (destination.prefix.len == 0) {
                    if (destination.property(&.{}, .value_occupied)) |to| {
                        try operations.append(allocator, .{
                            .operation = .{ .property = .{ .target = to, .action = .{ .require = false } } },
                            .diagnostic = transfer.destination,
                        });
                        try operations.append(allocator, booleanWrite(to, true));
                    } else if (custody != null) return error.InvalidInterface;
                }
                if (custody == null and destination.get(&.{}, .value_custody) != null) return error.InvalidInterface;
            }
            if (custody) |token| {
                try operations.append(allocator, .{
                    .operation = .{ .property = .{ .target = try destination.custody(), .source = token, .action = .move_linear } },
                    .diagnostic = transfer.destination,
                });
            }
            for (source.layout) |port| {
                const suffix = source.contained(port) orelse continue;
                const property = port.property;
                const kind = property.kind;
                // The selected variant tag guards this transfer. It is not
                // part of the payload. A receipt at the root still is.
                if (suffix.len == 0 and (kind == .variant_tag or kind == .value_custody)) continue;
                switch (kind) {
                    .generation_snapshot, .value_custody, .variant_tag, .acquisition_receipt, .execution_receipt => {},
                    // These properties belong to the carrier or to a
                    // referent. Moving an observation never moves its target.
                    else => continue,
                }
                if (kind == .generation_snapshot) {
                    const target = destination.get(suffix, .reference_origin) orelse return error.UnsupportedProjection;
                    const stored = source.get(suffix, .reference_origin) != null;
                    const observation: ReferenceOperand = if (stored) .stored(property.region) else .{ .region = property.region, .observation = property };
                    try operations.append(allocator, .{ .operation = .{ .observe = .{
                        .source = observation,
                        .destination = target.property.region,
                        .mode = if (stored and transfer.carrier != .copy) .move else .copy,
                    } } });
                    continue;
                }
                const target = destination.get(suffix, kind) orelse return error.UnsupportedProjection;
                if (kind == .variant_tag) {
                    try operations.append(allocator, .{ .operation = .{ .property = .{ .target = target.property, .source = property, .action = .copy } } });
                    continue;
                }
                if (transfer.carrier == .copy) return error.UnsupportedProjection;
                if (kind == .value_custody) {
                    // Inactive alternatives transfer an absent token. A
                    // projected child outside a choice must be present.
                    if (!conditionalMember(suffix)) try operations.append(allocator, .{
                        .operation = .{ .property = .{ .target = property, .action = .{ .require_available = true } } },
                        .diagnostic = transfer.source,
                    });
                    if (@TypeOf(source) == Port.View) try operations.append(allocator, renewField(property.region));
                    if (destination.get(suffix, .value_generation) != null)
                        try operations.append(allocator, renewField(target.property.region));
                }
                try operations.append(allocator, .{ .operation = .{ .property = .{
                    .target = target.property,
                    .source = property,
                    .action = .move_linear,
                } }, .diagnostic = transfer.destination });
            }
            if (transfer.carrier == .value and custody == null)
                try initializeFields(allocator, destination, operations);
        }

        fn initializeFields(allocator: std.mem.Allocator, target: anytype, writes: *std.ArrayList(effect_instruction.Instruction)) !void {
            // Occupancy belongs to the destination place, independently
            // of the active tag, receipt or saved observation.
            if (target.prefix.len == 0) {
                for (target.layout) |leaf| {
                    const path = target.member(leaf) orelse continue;
                    if (path.len != 0 and leaf.property.kind == .local_control)
                        try writes.append(allocator, booleanWrite(leaf.property, true));
                }
            }
        }

        fn renewField(region: u32) effect_instruction.Instruction {
            return .{ .operation = .{ .property = .{ .target = fieldVersion(region), .action = .fresh } } };
        }

        fn variantTag(inputs: []const Port, values: []const Port, binding: Graph.GlobalBindingId, variant: u32) ?Property {
            for ([_][]const Port{ inputs, values }) |layout| {
                for (layout) |port| {
                    if (port.binding == binding and port.property.kind == .variant_tag and port.projections.len == 1 and port.projections[0].variant == variant)
                        return port.property;
                }
            }
            return null;
        }

        fn variantCount(graph: *const Graph.GlobalSemanticGraph, ty: Graph.GlobalTypeId) u32 {
            const shape = value_shape.describe(graph, ty);
            return if (shape == .choice) shape.choice.len else 0;
        }

        fn choiceOwner(graph: *const Graph.GlobalSemanticGraph, inputs: []const Port, snapshots: *const Snapshots, expression: Site) ?u32 {
            if (snapshots.evaluated(expression)) |value| return (value.leaf(&.{}, .value_custody) orelse return null).region;
            const node = graph.node(expression).content;
            return if (node == .binding_use) ownerRegion(inputs, snapshots.aggregate_ports, node.binding_use) else null;
        }

        fn choiceOccupancy(graph: *const Graph.GlobalSemanticGraph, inputs: []const Port, snapshots: *const Snapshots, expression: Site) ?Property {
            if (choiceOwner(graph, inputs, snapshots, expression)) |region| return ownerPorts(region)[1];
            const selected = graph.node(expression).content;
            if (selected != .binding_use) return null;
            return (findValuePort(snapshots.local_places, selected.binding_use, &.{}, .value_occupied) orelse return null).property;
        }

        fn appendVariantPorts(
            allocator: std.mem.Allocator,
            binding: anytype,
            paths: std.mem.Allocator,
            prefix: []const Projection,
            variant_count: u32,
            next_region: *usize,
            ports: *std.ArrayList(Property),
            values: *std.ArrayList(layout_ports.ValuePort(@TypeOf(binding))),
        ) !void {
            // Each coordinate is the predicate that its variant is active.
            // A well-formed incoming Choice has exactly one active variant.
            for (0..variant_count) |variant| {
                const tag_region = std.math.cast(u30, next_region.*) orelse return error.GraphTooLarge;
                next_region.* += 1;
                const property: Property = .{ .region = tag_region, .kind = .variant_tag };
                const path = try paths.alloc(Projection, prefix.len + 1);
                @memcpy(path[0..prefix.len], prefix);
                path[prefix.len] = .{ .variant = @intCast(variant) };
                try ports.append(allocator, property);
                try values.append(allocator, .{ .binding = binding, .property = property, .projections = path });
            }
        }

        fn ownerRegion(inputs: []const Port, values: []const Port, binding: Graph.GlobalBindingId) ?u32 {
            for ([_][]const Port{ inputs, values }) |layout| {
                for (layout) |port| {
                    if (port.binding == binding and port.projections.len == 0 and port.property.kind == ownerPorts(port.property.region)[0].kind) return port.property.region;
                }
            }
            return null;
        }

        // A stored value has one carrier. The observation used to reach
        // the carrier belongs to the access, never to its stored fields.
        // Selection is pure. Evaluate the access once, before transferring
        // any leaf, even when the consumer ignores the value.
        const Place = struct {
            binding: Graph.GlobalBindingId,
            path: []const Projection = &.{},
            via: ?ReferenceOperand = null,
            selected: ?Snapshots.Slot = null,

            fn through(self: Place) bool {
                return self.path.len != 0 and self.path[0] == .dereference;
            }

            fn member(self: Place) []const Projection {
                return self.path[@intFromBool(self.through())..];
            }

            // A saved pointer contributes the observation to validate.
            // Its contents still live in the selected carrier.
            fn fromView(boundary: []const Port, snapshots: *const Snapshots, view: ReferenceOperand, slot: ?Snapshots.Slot, projection: ProjectionBuffer) !Place {
                const path = projection.reverse;
                if (slot) |captured| {
                    const selection = captured.selection orelse return error.UnsupportedProjection;
                    if (view.originProperty() != null and selection.owner == null) return error.UnsupportedProjection;
                    try path.appendSlice(projection.allocator, selection.reverse);
                } else if (view.originProperty() != null) return error.UnsupportedProjection;
                const layout = if (Property.isLexicalRegion(view.region)) snapshots.aggregate_ports else boundary;
                const parent = Port.placeRoot(layout, view.region) orelse return error.UnsupportedProjection;
                if (parent.property.kind == .generation) try path.append(projection.allocator, .dereference);
                std.mem.reverse(Projection, path.items);
                return .{ .binding = parent.binding, .path = path.items, .via = view, .selected = slot };
            }

            fn resolve(graph: *const Graph.GlobalSemanticGraph, boundary: []const Port, snapshots: *const Snapshots, storage: StorageOperand, projection: ProjectionBuffer) !Place {
                const root = switch (storage) {
                    .direct => |root| root,
                    .indirect => |pointer| direct: {
                        const shape = value_shape.describe(graph, graph.node(pointer).ty orelse return error.UnsupportedBody);
                        if (shape != .reference or shape.reference.mutability != .read_write) return error.UnsupportedProjection;
                        if (snapshots.atOperand(graph, pointer)) |slot|
                            return fromView(boundary, snapshots, try slot.observed(), slot, projection);
                        switch (try StorageOperand.selected(graph, snapshots, pointer, projection)) {
                            .direct => |root| break :direct root,
                            .indirect => |root| {
                                const view = try resolveReference(graph, projection.allocator, boundary, snapshots, root, &.{});
                                return fromView(boundary, snapshots, view, null, projection);
                            },
                        }
                    },
                };
                std.mem.reverse(Projection, projection.reverse.items);
                return .{ .binding = try forwardedBinding(graph, root), .path = projection.reverse.items };
            }

            fn contents(self: Place, layout: []const Port) Port.View {
                return Port.view(layout, self.binding, self.path);
            }

            fn requireIndependent(self: Place, graph: *const Graph.GlobalSemanticGraph) !void {
                var parent = graph.binding(self.binding).ty;
                if (self.through()) parent = value_shape.projectedType(graph, parent, .dereference) orelse return error.UnsupportedProjection;
                for (self.member()) |projection| {
                    if (projection != .field or !value_shape.independentFields(graph, parent) or @import("../global/types.zig").hasDestructor(graph, parent))
                        return error.UnsupportedProjection;
                    parent = value_shape.projectedType(graph, parent, projection) orelse return error.UnsupportedProjection;
                }
            }

            fn requireConsumption(self: Place, allocator: std.mem.Allocator, graph: *const Graph.GlobalSemanticGraph, boundary: []const Port, values: []const Port, site: Site, use: enum { move, destroy }, sites: *Sites, operations: *std.ArrayList(effect_instruction.Instruction)) ![2]Property {
                const step: u32 = if (use == .move) DiagnosticSite.move_occupancy_step else DiagnosticSite.destroy_occupancy_step;
                if (self.selected) |slot| try checkSelection(allocator, slot, site, sites, operations);
                if (self.through()) {
                    const parent = self.via orelse return error.UnsupportedProjection;
                    try requireObservationAccess(allocator, parent, site, .{ .value = true }, sites, operations);
                    const root = storageOwnerPorts(parent.region);
                    if (self.member().len == 0)
                        try requireCustody(allocator, null, root[0], true, site, step, sites, operations);
                    try requireIntact(.value, allocator, graph, boundary, self.selected, self.binding, self.member(), site, step, sites, operations);
                    return root;
                }
                const region = ownerRegion(boundary, values, self.binding) orelse return error.UnsupportedBody;
                if (self.via) |view| {
                    if (view.region != region) return error.UnsupportedProjection;
                    try requireLiveObservation(allocator, view, site, sites, operations);
                }
                try requireOwner(allocator, graph, boundary, values, self.binding, region, self.member(), site, if (use == .move) .move else .destroy, sites, operations);
                return ownerPorts(region);
            }

            fn indirect(graph: *const Graph.GlobalSemanticGraph, snapshots: *const Snapshots, pointer: Site) ?Place {
                const address = graph.node(pointer).content;
                if (address == .address_of) {
                    const target = graph.node(address.address_of).content;
                    return if (target == .binding_use) .{ .binding = target.binding_use } else null;
                }
                const slot = snapshots.atOperand(graph, pointer) orelse return null;
                const selection = slot.selection orelse return null;
                if (selection.reverse.len != 0) return null;
                const view = slot.observed() catch return null;
                if (!Property.isLexicalRegion(view.region) or view.originProperty() != null) return null;
                const root = Port.placeRoot(snapshots.aggregate_ports, view.region) orelse return null;
                return .{ .binding = root.binding, .via = view };
            }

            fn moved(graph: *const Graph.GlobalSemanticGraph, snapshots: *const Snapshots, site: Site) !Place {
                const expression = graph.node(site).content;
                if (expression != .move_value) return error.UnsupportedBody;
                return switch (graph.node(expression.move_value).content) {
                    .binding_use => |binding| .{ .binding = binding },
                    .dereference => |load| blk: {
                        const pointer = value_shape.describe(graph, graph.node(load.pointer).ty orelse return error.UnsupportedBody);
                        if (pointer != .reference or pointer.reference.mutability != .read_write) return error.UnsupportedBody;
                        break :blk indirect(graph, snapshots, load.pointer) orelse return error.UnsupportedBody;
                    },
                    else => error.UnsupportedBody,
                };
            }

            fn property(place: Place, boundary: []const Port, values: []const Port, path: []const Projection, kind: Property.Kind) ?Property {
                return Port.view(values, place.binding, &.{}).property(path, kind) orelse
                    Port.view(boundary, place.binding, &.{}).property(path, kind);
            }
        };

        fn referentPorts(region: u32) [semantics.regionPorts(0).len + 3]Property {
            return semantics.regionPorts(region) ++ [3]Property{
                .{ .region = region, .kind = .generation_snapshot },
                .{ .region = region, .kind = .read_authority },
                .{ .region = region, .kind = .backing_valid },
            };
        }

        fn appendValuePorts(
            graph: *const Graph.GlobalSemanticGraph,
            allocator: std.mem.Allocator,
            paths: std.mem.Allocator,
            binding: anytype,
            ty: Graph.GlobalTypeId,
            next_region: *usize,
            ports: *std.ArrayList(Property),
            boundary: *std.ArrayList(layout_ports.ValuePort(@TypeOf(binding))),
            side: ReferenceBoundary,
        ) !void {
            const Key = @TypeOf(binding);
            const Layout = struct {
                graph: *const Graph.GlobalSemanticGraph,
                allocator: std.mem.Allocator,
                paths: std.mem.Allocator,
                binding: Key,
                next_region: *usize,
                ports: *std.ArrayList(Property),
                boundary: *std.ArrayList(layout_ports.ValuePort(Key)),
                whole_owner: bool,
                side: ReferenceBoundary,
                owned_field: bool = false,

                fn borrowed(self: @This()) bool {
                    return self.side == .through or self.side == .contents or self.side == .lend;
                }

                fn project(self: @This(), path: []const Projection) ![]const Projection {
                    return self.projectWithSuffix(path, &.{});
                }

                fn projectWithSuffix(self: @This(), path: []const Projection, suffix: []const Projection) ![]const Projection {
                    const prefix: []const Projection = switch (self.side) {
                        .input, .result, .detached, .local => &.{},
                        .contents, .lend => &.{.dereference},
                        .through => |steps| steps,
                    };
                    return std.mem.concat(self.paths, Projection, &.{ prefix, path, suffix });
                }

                pub fn visit(self: *@This(), leaf_ty: Graph.GlobalTypeId, shape: value_shape.Shape, path: []const Projection) !bool {
                    const leaf = value_shape.Value.fromType(self.graph, leaf_ty);
                    if (self.side == .lend) {
                        if (shape == .reference) {
                            if (!value_shape.isPlainExecutionStorage(self.graph, shape.reference.child))
                                return error.UnsupportedExecution;
                        } else if (shape == .record and !leaf.carries_address and value_shape.independentFields(self.graph, leaf_ty)) {
                            if (@import("../global/types.zig").hasDestructor(self.graph, leaf_ty)) return error.UnsupportedExecution;
                            return true;
                        } else if (value_shape.isPlainExecutionStorage(self.graph, leaf_ty)) return false else return error.UnsupportedExecution;
                    }
                    // A borrowed layout currently names independent fields.
                    // Never collapse indexed or conditional child custody
                    // into an unconditional token on the enclosing place.
                    if (self.borrowed() and (shape == .array or shape == .choice or shape == .unresolved_payload) and
                        value_shape.containsCustody(self.graph, leaf_ty)) return error.UnsupportedProjection;
                    // The envelope can carry custody, a discriminant, both
                    // or neither. Each payload contributes its own leaves.
                    if (path.len == 0 and !self.borrowed()) {
                        if (self.whole_owner) {
                            const region = std.math.cast(u30, self.next_region.*) orelse return error.GraphTooLarge;
                            self.next_region.* += 1;
                            const place = if (self.side == .local) Property.lexicalRegion(std.math.cast(u31, @intFromEnum(self.binding)) orelse return error.GraphTooLarge) else region;
                            for (ownerPorts(place)) |property| {
                                try self.ports.append(self.allocator, property);
                                try self.boundary.append(self.allocator, .{ .binding = self.binding, .property = property });
                            }
                        }
                    }
                    // The active payload uses the envelope's root. Independent
                    // owned fields retain their own identities at their paths.
                    if (self.whole_owner and path.len != 0 and
                        path[path.len - 1] == .field and value_shape.containsCustody(self.graph, leaf_ty))
                    {
                        self.owned_field = true;
                        const ordinal = std.math.cast(u29, self.next_region.*) orelse return error.GraphTooLarge;
                        const region = Property.fieldRegion(ordinal, self.borrowed());
                        self.next_region.* += 1;
                        const projections = try self.project(path);
                        for ([_]Property.Kind{ .value_custody, .value_generation }) |kind| {
                            // A move transports custody. The version belongs
                            // to the place and only crosses a borrowed boundary.
                            if (kind == .value_generation and !self.borrowed()) continue;
                            const property: Property = .{ .region = region, .kind = kind };
                            try self.ports.append(self.allocator, property);
                            try self.boundary.append(self.allocator, .{
                                .binding = self.binding,
                                .property = property,
                                .projections = projections,
                            });
                        }
                    }
                    if (shape == .record) {
                        const types = @import("../global/types.zig");
                        if (types.receiptKind(self.graph, leaf_ty)) |receipt| {
                            // Even a borrow which cannot spend a receipt must
                            // check it before overwriting its representation.
                            switch (receipt) {
                                .execution => {
                                    if (!self.whole_owner) return error.UnsupportedProjection;
                                    try appendReceiptPort(.execution_receipt, self.allocator, self.binding, try self.project(path), self.next_region, self.ports, self.boundary);
                                },
                                .acquisition => {
                                    if (shape.record.len != 1 or !types.isBuiltin(self.graph, self.graph.fields.items[shape.record.start].ty, .UIntNative))
                                        return error.InvalidInterface;
                                    const payload = try self.projectWithSuffix(path, &.{.{ .field = 0 }});
                                    try appendReceiptPort(.acquisition_receipt, self.allocator, self.binding, payload, self.next_region, self.ports, self.boundary);
                                },
                            }
                            return false;
                        }
                    }
                    if (shape == .choice and ((!self.borrowed() and (path.len == 0 or value_shape.containsCustody(self.graph, leaf_ty))) or value_shape.containsObservation(self.graph, leaf_ty))) {
                        try appendVariantPorts(self.allocator, self.binding, self.paths, try self.project(path), shape.choice.len, self.next_region, self.ports, self.boundary);
                        return true;
                    }
                    if (shape == .record and !leaf.carries_address) return true;
                    const plain = (self.side == .result or self.side == .local) and !self.whole_owner and path.len != 0 and path[0] != .variant and valueFact(self.graph, leaf_ty) != null;
                    // A moved handle carries its captured receiver evidence.
                    // Dispatch still requires a resolved descriptor or contract.
                    if (!leaf.observesStorage() and !plain) return false;
                    const region = std.math.cast(u30, self.next_region.*) orelse return error.GraphTooLarge;
                    self.next_region.* += 1;
                    const projections = try self.project(path);
                    if (plain) {
                        const property: Property = .{ .region = region, .kind = .local_control };
                        try self.ports.append(self.allocator, property);
                        try self.boundary.append(self.allocator, .{ .binding = self.binding, .property = property, .projections = projections });
                        return false;
                    }
                    const observation = referencePorts(region);
                    const referent = referentPorts(region);
                    // A replaceable field stores the observation itself. The
                    // referent of its entry value need not survive a write.
                    const stored = referent ++ [1]Property{observation[0]};
                    // A by-value address can be forwarded without access, or
                    // used to select storage. Keep its origin and the possible
                    // referent together until publication removes unused ports.
                    // Safe references move with the owner. A raw address or
                    // erased capture needs its own field replacement evidence.
                    const replaceable = self.borrowed() and self.side != .lend and (self.owned_field or shape == .reference);
                    const properties: []const Property = if (self.side == .contents) blk: {
                        if (shape != .reference or !replaceable) return error.UnsupportedProjection;
                        break :blk observation[0..2];
                    } else if (replaceable or (leaf.carries_address and self.side == .input))
                        &stored
                    else if (self.side == .result or self.side == .detached or self.side == .local or (shape != .reference and !self.borrowed()))
                        &observation
                    else
                        &referent;
                    for (properties) |property| {
                        try self.ports.append(self.allocator, property);
                        try self.boundary.append(self.allocator, .{
                            .binding = self.binding,
                            .property = property,
                            .stored_observation = replaceable and (property.kind == .reference_origin or property.kind == .generation_snapshot),
                            .projections = projections,
                        });
                    }
                    return false;
                }
            };
            try value_shape.walk(graph, ty, allocator, Layout{
                .graph = graph,
                .allocator = allocator,
                .paths = paths,
                .binding = binding,
                .next_region = next_region,
                .ports = ports,
                .boundary = boundary,
                .whole_owner = value_shape.transport(graph, ty).movesOwner(),
                .side = side,
            });
        }

        const Instructions = std.ArrayList(effect_instruction.Instruction);

        // Only the installations share the old memory version. Source
        // validation can include a traversal, access or custody check.
        fn commitSnapshot(allocator: std.mem.Allocator, operations: *Instructions, writes: []effect_instruction.Instruction) !void {
            for (writes) |*write| {
                if (write.operation == .property and write.operation.property.target.kind.requiresDisposition())
                    return error.UnsupportedProjection;
                write.parallel_copy = true;
            }
            try operations.appendSlice(allocator, writes);
        }

        // Evaluate against the current flow node and a fixed layout.
        const Evaluation = struct {
            allocator: std.mem.Allocator,
            graph: *const Graph.GlobalSemanticGraph,
            inputs: []const Graph.GlobalBindingId,
            boundary: []const Port,
            snapshots: *const Snapshots,
            locals: *const std.AutoHashMapUnmanaged(Graph.GlobalBindingId, u32),
            ports: []const Property,
            sites: *Sites,

            fn initializeOwner(ev: *const Evaluation, update: ValueWrite, root: Site, operations: *std.ArrayList(effect_instruction.Instruction)) anyerror!void {
                if (ev.snapshots.evaluated(root) == null and ev.graph.node(root).content == .move_value) {
                    var path: std.ArrayList(Projection) = .empty;
                    defer path.deinit(ev.allocator);
                    const buffer: ProjectionBuffer = .{ .allocator = ev.allocator, .reverse = &path };
                    const storage = try StorageOperand.resolvePlace(ev.graph, ev.graph.node(root).content.move_value, buffer);
                    const place = try Place.resolve(ev.graph, ev.boundary, ev.snapshots, storage, buffer);
                    if (place.binding == update.binding) return error.UnsupportedBody;
                    const carrier = try place.requireConsumption(ev.allocator, ev.graph, ev.boundary, ev.snapshots.aggregate_ports, root, .move, ev.sites, operations);
                    const contents = if (place.through() or !Property.isLexicalRegion(carrier[0].region)) ev.boundary else ev.snapshots.aggregate_ports;
                    const custody = if (place.member().len == 0) whole: {
                        try vacate(ev.allocator, operations, carrier[1]);
                        break :whole carrier[0];
                    } else field: {
                        try place.requireIndependent(ev.graph);
                        const field = findValuePort(contents, place.binding, place.path, .value_custody) orelse return error.UnsupportedProjection;
                        try operations.append(ev.allocator, renewField(field.property.region));
                        break :field field.property;
                    };
                    return update.moveFrom(ev.allocator, ev.snapshots.aggregate_ports, place.contents(contents), .{ .token = custody }, root, ev.sites, operations);
                }

                // Walk written fields in evaluation order. The first captured
                // value supplies a whole subtree. Never reopen its initializer.
                if (update.layout) |layout| return ev.assemble(OperandPort.view(layout, update.operand, &.{}), root, operations, operations);
                return ev.assemble(Port.view(ev.snapshots.aggregate_ports, update.binding orelse return error.InvalidInterface, &.{}), root, operations, operations);
            }

            // Establish the discriminant without publishing a value. Even
            // an inactive payload cannot hide an outstanding obligation.
            fn selectVariant(ev: *const Evaluation, destination: anytype, tag: u32, site: Site, operations: *std.ArrayList(effect_instruction.Instruction)) !void {
                for (destination.layout) |leaf| {
                    const path = destination.member(leaf) orelse continue;
                    const target = leaf.property;
                    switch (target.kind) {
                        .variant_tag => if (path.len != 0)
                            try operations.append(ev.allocator, booleanWrite(target, path.len == 1 and path[0].variant == tag)),
                        .local_control => if (path.len == 0) try operations.append(ev.allocator, booleanWrite(target, tag != 0)),
                        .reference_origin => try clearObservation(ev.allocator, target.region, operations),
                        .custody, .value_custody, .acquisition_receipt, .execution_receipt => try appendAccessCheck(ev.allocator, ev.sites, operations, site, DiagnosticSite.result_vacancy_step, .{ .target = target, .action = .{ .require_available = false } }),
                        else => {},
                    }
                }
            }

            // Use the ordinary discriminant and vacancy operations. A
            // verified, self-contained result introduces only the tokens
            // belonging to the selected variant.
            fn construct(ev: *const Evaluation, destination: anytype, shape: value_shape.Construction, tag: u32, contract: MethodContract, site: Site, operations: *Instructions) !void {
                const role = ownership(contract, 0, tag);
                try ev.selectVariant(destination, tag, site, operations);
                for (destination.layout) |leaf| {
                    const path = destination.member(leaf) orelse continue;
                    switch (leaf.property.kind) {
                        .variant_tag => if (path.len != 1) return error.UnsupportedVirtual,
                        .occupancy, .value_occupied => try operations.append(ev.allocator, booleanWrite(leaf.property, true)),
                        .custody, .value_custody => if (shape.hasToken(ev.graph, tag, path))
                            try ev.claim(leaf.property, site, operations),
                        .acquisition_receipt => if (shape.hasToken(ev.graph, tag, path)) {
                            if (role == null or !role.?.acquisition) return error.ContractAcquisitionUndeclared;
                            try appendAccessCheck(ev.allocator, ev.sites, operations, site, DiagnosticSite.result_vacancy_step, .{
                                .target = leaf.property,
                                .action = .fresh,
                            });
                        },
                        else => return error.UnsupportedVirtual,
                    }
                }
            }

            // A fresh owner is assembled directly into vacant storage.
            fn route(ev: *const Evaluation, update: ValueWrite, value: Site, reads: *Instructions, writes: *Instructions) !void {
                if (update.layout) |layout| {
                    try ev.assemble(OperandPort.view(layout, update.operand, &.{}), value, reads, writes);
                } else {
                    const into = Port.view(ev.snapshots.aggregate_ports, update.binding orelse return error.UnsupportedBody, update.field orelse &.{});
                    try ev.assemble(into, value, reads, writes);
                }
            }

            // Copyable values can overlap their destination. Emit their
            // reads in source order and commit their writes together.
            fn assemble(ev: *const Evaluation, target: anytype, value: Site, reads: *Instructions, writes: *Instructions) anyerror!void {
                const graph = ev.graph;
                const types = @import("../global/types.zig");
                const node = graph.node(value);
                const ty = node.ty orelse return error.UnsupportedBody;
                const shape = value_shape.Value.fromType(graph, ty);
                const owns = value_shape.containsCustody(graph, ty);
                if (owns and reads != writes) return error.UnsupportedProjection;

                if (ev.snapshots.evaluated(value)) |temporary| {
                    if (temporary.layout.len == 0) {
                        // A scalar snapshot has one port. Packing a receipt
                        // must still consume that port or reject the source.
                        if (owns) return error.InvalidInterface;
                        try ev.install(target, value, reads, writes);
                    } else {
                        try transferEvaluated(ev.allocator, OperandPort.view(temporary.layout, value, &.{}), target, .{
                            .source = try recordDiagnostic(ev.allocator, ev.sites, value, DiagnosticSite.move_occupancy_step),
                            .destination = try recordDiagnostic(ev.allocator, ev.sites, value, DiagnosticSite.cleanup_retirement_step),
                            .carrier = if (owns) .value else .copy,
                        }, writes);
                    }
                } else if (node.content == .choice_literal and (owns or value_shape.containsObservation(graph, ty))) {
                    const tag = try literalVariant(graph, value);
                    try ev.selectVariant(target, tag, value, writes);
                    if (node.content.choice_literal.payload) |payload| {
                        try ev.assemble(target.child(.{ .variant = tag }) orelse return error.InvalidInterface, payload, reads, writes);
                        if (value_shape.containsCustody(graph, graph.node(payload).ty orelse return error.UnsupportedBody)) return;
                    }
                    if (types.hasDestructor(graph, ty)) try ev.claim(try target.custody(), value, writes);
                } else if (node.content == .struct_value_literal and !shape.carries_address) {
                    const literal = node.content.struct_value_literal;
                    const fields = shape.shape.literalFields() orelse return error.UnsupportedBody;
                    if (fields.len != literal.fields.len or !value_shape.independentFields(graph, ty)) return error.UnsupportedBody;
                    if (owns and types.receiptKind(graph, ty) == .execution) return error.UnsupportedBody;
                    for (graph.value_fields.items[literal.fields.start..][0..literal.fields.len], 0..) |field, pos| {
                        const name = graph.text(field.name);
                        const index: u32 = if (pos < literal.dispatch_prefix_positional_count or name.len == 0) @intCast(pos) else (types.findField(graph, ty, name) orelse return error.InvalidInterface).index;
                        if (owns) {
                            const part = value_shape.transport(graph, graph.fields.items[fields.start + index].ty);
                            if (!part.copyable and !part.movesOwner()) return error.UnsupportedBody;
                        }
                        if (target.child(.{ .field = index })) |child| {
                            try ev.assemble(child, field.value, reads, writes);
                        } else {
                            if (value_shape.containsCustody(graph, graph.node(field.value).ty orelse return error.UnsupportedBody)) return error.UnsupportedProjection;
                            try ev.readArgument(field.value, reads);
                        }
                    }
                    if (owns) try ev.claim(try target.custody(), value, writes);
                } else {
                    if (owns) return error.UnsupportedBody;
                    try ev.readArgument(value, reads);
                    const source = if (node.content == .move_value) node.content.move_value else value;
                    try ev.install(target, source, reads, writes);
                }

                try initializeFields(ev.allocator, target, writes);
            }

            fn claim(ev: *const Evaluation, target: Property, value: Site, writes: *Instructions) !void {
                try appendAccessCheck(ev.allocator, ev.sites, writes, value, DiagnosticSite.result_vacancy_step, .{
                    .target = target,
                    .action = .acquire_custody,
                });
            }

            // Leaf values or a stored aggregate. Literal projections were
            // consumed during construction, never searched by destination.
            fn install(ev: *const Evaluation, destination: anytype, root: Site, reads: *Instructions, writes: *Instructions) !void {
                for (destination.layout) |leaf| {
                    const member = destination.member(leaf) orelse continue;
                    const target = leaf.property;
                    const source = ValueSource{ .site = root, .path = member };
                    switch (target.kind) {
                        .variant_tag => if (member.len != 0) {
                            const tag = try source.property(ev.allocator, ev.graph, ev.boundary, ev.snapshots, .variant_tag);
                            try writes.append(ev.allocator, .{ .operation = .{ .property = .{ .target = target, .source = tag, .action = .copy } } });
                        },
                        .reference_origin => {
                            const reference = try resolveStoredObservation(ev.graph, ev.allocator, ev.boundary, ev.snapshots, root, member, .{ .read = .{ .sites = ev.sites, .operations = reads } });
                            if (reference) |ref| try transportObservation(ev.allocator, target.region, ref, root, ev.sites, writes) else try clearObservation(ev.allocator, target.region, writes);
                        },
                        .acquisition_receipt => {
                            // Only packing a genuine acquisition moves this
                            // leaf. Transported aggregates keep inactive leaves.
                            const receipt = try source.property(ev.allocator, ev.graph, ev.boundary, ev.snapshots, .acquisition_receipt);
                            try appendAccessCheck(ev.allocator, ev.sites, reads, root, DiagnosticSite.receipt_required_step, .{
                                .target = receipt,
                                .action = .{ .require_available = true },
                            });
                            try appendAccessCheck(ev.allocator, ev.sites, writes, root, DiagnosticSite.receipt_vacancy_step, .{
                                .target = target,
                                .source = receipt,
                                .action = .move_linear,
                            });
                        },
                        // Only the value's tokens move. A reference field
                        // can share its path with custody of the referent.
                        .execution_receipt, .value_custody => return error.UnsupportedProjection,
                        else => {},
                    }
                }
            }

            // Match has already checked the tag and the envelope. Read
            // the selected value directly from its evaluated projection.
            fn extract(ev: *const Evaluation, from: anytype, to: Port.View, moving: bool, site: Site, operations: *std.ArrayList(effect_instruction.Instruction)) !void {
                const owns = to.get(&.{}, .value_custody) != null;
                if (owns and !moving) return error.UnsupportedProjection;
                try transferEvaluated(ev.allocator, from, to, .{
                    .source = try recordDiagnostic(ev.allocator, ev.sites, site, DiagnosticSite.move_occupancy_step),
                    .destination = try recordDiagnostic(ev.allocator, ev.sites, site, DiagnosticSite.cleanup_retirement_step),
                    .carrier = if (owns) .{ .token = try from.custody() } else if (moving) .storage else .copy,
                }, operations);
            }

            fn readArgument(ev: *const Evaluation, expression: Site, reads: *std.ArrayList(effect_instruction.Instruction)) anyerror!void {
                if (ev.snapshots.evaluated(expression) != null) return;
                const operand = ev.graph.node(expression);
                const ty = operand.ty orelse return error.UnsupportedBody;
                if (operand.content == .move_value and value_shape.transport(ev.graph, ty).copiesObservations()) {
                    try accessValue(ev.allocator, ev.graph, ev.boundary, ev.snapshots, operand.content.move_value, .take, ev.sites, reads);
                    return;
                }
                const fact = valueFact(ev.graph, ty);
                if (fact == .initialization or (fact == .choice_tag and operand.content == .choice_literal))
                    return ev.readPlain(expression, reads);
                switch (operand.content) {
                    .function_call => |call| {
                        if (referenceCopyOperand(ev.graph, call)) |copy| return ev.readArgument(copy.source, reads);
                        return ev.readPlain(expression, reads);
                    },
                    .binding_use => try accessValue(ev.allocator, ev.graph, ev.boundary, ev.snapshots, expression, .read, ev.sites, reads),
                    .bool_literal, .int_literal, .float_literal, .char_literal => {},
                    .address_of => {
                        const reference = try resolveStoredObservation(ev.graph, ev.allocator, ev.boundary, ev.snapshots, expression, &.{}, .unavailable) orelse return error.UnsupportedStorageEstablishment;
                        try requireObservationAccess(ev.allocator, reference, expression, .address, ev.sites, reads);
                    },
                    .dereference, .struct_field_access => {
                        if (!value_shape.Value.fromType(ev.graph, ty).observesStorage()) {
                            const base = ev.graph.node(try peelFields(ev.graph, expression, null));
                            if ((base.content != .binding_use and base.content != .dereference) or
                                !value_shape.transport(ev.graph, base.ty orelse return error.UnsupportedBody).copiesObservations() or !value_shape.transport(ev.graph, ty).copiesObservations())
                                return error.UnsupportedBody;
                            // Loading the envelope checks its place. Only selecting
                            // an active payload can demand the stored observation.
                            return accessValue(ev.allocator, ev.graph, ev.boundary, ev.snapshots, expression, .read, ev.sites, reads);
                        }
                        _ = try resolveReadReference(ev.graph, ev.allocator, ev.boundary, ev.snapshots, expression, ev.sites, reads);
                    },
                    .choice_literal => |literal| {
                        if (value_shape.containsCustody(ev.graph, ty)) return error.UnsupportedBody;
                        if (literal.payload) |payload| try ev.readArgument(payload, reads);
                    },
                    .struct_value_literal => |record| {
                        const fields = value_shape.describe(ev.graph, ty).literalFields() orelse return error.UnsupportedBody;
                        if (fields.len != record.fields.len or
                            value_shape.containsCustody(ev.graph, ty))
                            return error.UnsupportedBody;
                        for (ev.graph.value_fields.items[record.fields.start..][0..record.fields.len]) |field|
                            try ev.readArgument(field.value, reads);
                    },
                    // A computed scalar passed as data needs its operand checks.
                    // Its truth value only matters when it controls a branch.
                    else => try ev.readPlain(expression, reads),
                }
            }

            fn readPlain(ev: *const Evaluation, root: Site, operations: *std.ArrayList(effect_instruction.Instruction)) anyerror!void {
                var pending: std.ArrayList(Site) = .empty;
                defer pending.deinit(ev.allocator);
                try pending.append(ev.allocator, root);
                while (pending.pop()) |site| {
                    if (ev.snapshots.evaluated(site) != null) continue;
                    const node = ev.graph.node(site);
                    const ty = node.ty orelse return error.UnsupportedBody;
                    if (valueFact(ev.graph, ty) == null) return error.UnsupportedBody;
                    switch (node.content) {
                        .int_literal, .float_literal, .bool_literal, .char_literal, .function_address => {},
                        .move_value => |source| {
                            if (ev.graph.node(source).content == .struct_field_access) {
                                try accessValue(ev.allocator, ev.graph, ev.boundary, ev.snapshots, source, .take, ev.sites, operations);
                                continue;
                            }
                            const place = try Place.moved(ev.graph, ev.snapshots, site);
                            if (place.via != null) return error.UnsupportedBody;
                            const binding = place.binding;
                            const coordinate = ev.locals.get(binding) orelse return error.UnsupportedBody;
                            const occupied = ev.ports[coordinate];
                            // Only an initialization bit can be consumed here.
                            // Addressed storage and linear leaves need their own transfer.
                            if (occupied.kind != .local_control or valueFact(ev.graph, ty) != .initialization)
                                return error.UnsupportedBody;
                            for (ev.snapshots.aggregate_ports) |leaf| if (leaf.binding == binding and leaf.property.kind.requiresDisposition())
                                return error.UnsupportedAcquisition;
                            _ = try accessPartition(ev.allocator, ev.graph, ev.snapshots, binding, &.{}, site, .take, ev.sites, operations);
                            try appendAccessCheck(ev.allocator, ev.sites, operations, site, DiagnosticSite.move_occupancy_step, booleanCheck(occupied.region, occupied.kind));
                            try operations.append(ev.allocator, booleanWrite(occupied, false));
                        },
                        .binding_use => |binding| {
                            _ = try accessPartition(ev.allocator, ev.graph, ev.snapshots, binding, &.{}, site, .read, ev.sites, operations);
                            if (!ev.locals.contains(binding) and std.mem.indexOfScalar(Graph.GlobalBindingId, ev.inputs, binding) != null) continue;
                            const coordinate = ev.locals.get(binding) orelse {
                                if (staticScalar(ev.graph, binding)) {
                                    if (ev.graph.binding(binding).mutability == .variable)
                                        try requireModuleAccess(ev.allocator, operations, ev.sites, site, binding, false);
                                    continue;
                                }
                                return error.UnsupportedBody;
                            };
                            // Boolean slots retain their actual value. Their
                            // initialization requires a separate fact.
                            if (valueFact(ev.graph, ty) != .initialization) return error.UnsupportedBody;
                            if (ev.ports[coordinate].kind == .occupancy)
                                try requireLocalGrant(ev.allocator, ev.sites, operations, site, ev.snapshots, ev.ports[coordinate].region, .read);
                            try appendAccessCheck(ev.allocator, ev.sites, operations, site, DiagnosticSite.read_occupancy_step, .{
                                .target = ev.ports[coordinate],
                                .action = .{ .require = true },
                            });
                        },
                        .dereference => |read| try requireStorageAccess(ev.allocator, ev.graph, ev.boundary, ev.snapshots, read.pointer, site, .read, ev.sites, operations),
                        .array_index => |access| {
                            // This summary represents whole-array initialization.
                            // Bounds are checked by the native array operation.
                            if (!value_shape.isPlainValue(ev.graph, access.array_type)) return error.UnsupportedBody;
                            try pending.appendSlice(ev.allocator, &.{ access.index, access.array_ptr });
                        },
                        .function_call => |call| {
                            if (call.callee_value != null) return error.UnsupportedBody;
                            const callee = ev.graph.function(call.callee);
                            // This primitive is lowered to immutable type
                            // geometry by both backends. It cannot reach storage.
                            if (callee.safety_primitive == .allocation_metadata_layout) {
                                if (callee.input.len != 0 or callee.output.len != 1) return error.InvalidInterface;
                                _ = try selectedCallArguments(ev.graph, call.input, callee.input);
                                continue;
                            }
                            if (callee.output.len == 0) return error.UnsupportedBody;
                            switch (callee.safety_primitive) {
                                .prepare_storage_metadata => {
                                    const arguments = try selectedCallArguments(ev.graph, call.input, callee.input);
                                    for (arguments) |argument|
                                        try ev.readArgument(argument.value, operations);
                                    // Plain elements have no companion state. Otherwise
                                    // preparation writes the reserved prefix without
                                    // reading or initializing any payload slot.
                                    const element = try @import("../global/types.zig").storageParticipant(ev.graph, call.callee);
                                    if (value_shape.isPlainValue(ev.graph, element)) continue;
                                    const accesses = @import("../primitives/registry.zig").memoryAccesses(callee.safety_primitive) orelse return error.UnsupportedBody;
                                    const formals = ev.graph.fields.items[callee.input.start..][0..callee.input.len];
                                    for (accesses) |access| {
                                        if (!access.backing or access.mode != .write or access.target.storage_domain != null) return error.UnsupportedBody;
                                        const argument = try primitiveArgument(ev.graph, formals, arguments, access.target.input_index);
                                        const address = try resolveReference(ev.graph, ev.allocator, ev.boundary, ev.snapshots, argument, access.target.projections);
                                        try validateBacking(ev.snapshots.checked_inputs.items, ev.allocator, ev.allocator, address, site, ev.sites, operations);
                                        try requireObservationAccess(ev.allocator, address, site, .backing_write, ev.sites, operations);
                                    }
                                    continue;
                                },
                                else => return error.UnsupportedBody,
                            }
                        },
                        .binary_operation => |binary| try pending.appendSlice(ev.allocator, &.{ binary.right, binary.left }),
                        .comparison => |compare| try pending.appendSlice(ev.allocator, &.{ compare.right, compare.left }),
                        .struct_field_access => |field| {
                            // A field read only needs its own path to be intact.
                            var path: std.ArrayList(Projection) = .empty;
                            defer path.deinit(ev.allocator);
                            const storage = try StorageOperand.resolvePlace(ev.graph, site, .{ .allocator = ev.allocator, .reverse = &path });
                            if (storage == .indirect) {
                                try requireStorageAccess(ev.allocator, ev.graph, ev.boundary, ev.snapshots, storage.indirect, site, .read, ev.sites, operations);
                                continue;
                            }
                            const base = ev.graph.node(storage.direct).content;
                            std.mem.reverse(Projection, path.items);
                            if (base == .binding_use) {
                                if (try accessPartition(ev.allocator, ev.graph, ev.snapshots, base.binding_use, path.items, site, .read, ev.sites, operations)) {
                                    // Only a plain aggregate has an additional whole-value
                                    // initialization bit. The first leaf of a structural
                                    // value may itself be an observation.
                                    if (valueFact(ev.graph, ev.graph.binding(base.binding_use).ty) == .initialization) {
                                        const coordinate = ev.locals.get(base.binding_use) orelse return error.UnsupportedProjection;
                                        try readPosition(ev.allocator, ev.ports[coordinate], site, ev.sites, operations);
                                    }
                                    continue;
                                }
                                if (plainOccupancy(ev.snapshots.aggregate_ports, base.binding_use, path.items)) |occupied| {
                                    try readPosition(ev.allocator, occupied, site, ev.sites, operations);
                                    continue;
                                }
                            }
                            switch (base) {
                                .binding_use => |binding| {
                                    if (ownerRegion(ev.boundary, ev.snapshots.aggregate_ports, binding)) |region| {
                                        try requireOwner(ev.allocator, ev.graph, ev.boundary, ev.snapshots.aggregate_ports, binding, region, path.items, site, .read, ev.sites, operations);
                                    } else if (std.mem.indexOfScalar(Graph.GlobalBindingId, ev.inputs, binding) == null) {
                                        try pending.append(ev.allocator, field.value);
                                    } else if (value_shape.containsCustody(ev.graph, ev.graph.binding(binding).ty)) {
                                        return error.UnsupportedBody;
                                    }
                                },
                                else => try pending.append(ev.allocator, field.value),
                            }
                        },
                        .array_literal => |array| {
                            if (array.elements.len != array.length) return error.UnsupportedBody;
                            const elements = ev.graph.node_refs.items[array.elements.start..][0..array.elements.len];
                            var remaining = elements.len;
                            while (remaining != 0) {
                                remaining -= 1;
                                try pending.append(ev.allocator, elements[remaining]);
                            }
                        },
                        .struct_value_literal => |record| {
                            const fields = value_shape.describe(ev.graph, ty).literalFields() orelse return error.UnsupportedBody;
                            // Lexical candidates are resolved by sema. The
                            // runtime record evaluates only its completed fields.
                            if (record.fields.len != fields.len) return error.UnsupportedBody;
                            const values = ev.graph.value_fields.items[record.fields.start..][0..record.fields.len];
                            // The pending list is LIFO. Evaluate fields in the
                            // order in which the Semantic Graph stores them.
                            var remaining = values.len;
                            while (remaining != 0) {
                                remaining -= 1;
                                try pending.append(ev.allocator, values[remaining].value);
                            }
                        },
                        .choice_payload_access => |access| {
                            const envelope = ev.graph.node(access.value);
                            const ty_id = envelope.ty orelse return error.UnsupportedBody;
                            if (envelope.content != .binding_use or valueFact(ev.graph, ty_id) != .choice_tag)
                                return error.UnsupportedBody;
                            const binding = envelope.content.binding_use;
                            try accessValue(ev.allocator, ev.graph, ev.boundary, ev.snapshots, access.value, .read, ev.sites, operations);
                            const property: Property = if (ev.locals.get(binding)) |coordinate|
                                ev.ports[coordinate]
                            else if (std.mem.indexOfScalar(Graph.GlobalBindingId, ev.inputs, binding)) |ordinal|
                                .{ .region = @intCast(ordinal), .kind = .control }
                            else
                                return error.UnsupportedBody;
                            try appendAccessCheck(ev.allocator, ev.sites, operations, site, DiagnosticSite.choice_payload_step, .{
                                .target = property,
                                .action = .{ .require = try choiceTag(ev.graph, ty_id, access.variant) },
                            });
                        },
                        .choice_literal => |choice| if (choice.payload) |payload| try pending.append(ev.allocator, payload),
                        else => return error.UnsupportedBody,
                    }
                }
            }
        };

        fn clearObservation(allocator: std.mem.Allocator, region: u32, operations: *std.ArrayList(effect_instruction.Instruction)) !void {
            for (referencePorts(region)) |property|
                try operations.append(allocator, .{ .operation = .{ .property = .{ .target = property, .action = .clear_observation } } });
        }

        fn transportObservation(
            allocator: std.mem.Allocator,
            region: u32,
            reference: ReferenceOperand,
            site: Site,
            sites: *Sites,
            operations: *std.ArrayList(effect_instruction.Instruction),
        ) !void {
            try operations.append(allocator, .{
                .operation = .{ .observe = .{ .source = reference, .destination = region } },
                .diagnostic = if (reference.observation.kind == .generation)
                    try recordDiagnostic(allocator, sites, site, DiagnosticSite.read_backing_step)
                else
                    null,
            });
        }

        fn pathsMayOverlap(graph: *const Graph.GlobalSemanticGraph, ty: Graph.GlobalTypeId, write: []const Projection, receipt: []const Projection) !bool {
            var parent = ty;
            for (write[0..@min(write.len, receipt.len)], receipt[0..@min(write.len, receipt.len)]) |left, right| {
                if (left != .field or right != .field or !value_shape.independentFields(graph, parent)) return true;
                if (left.field != right.field) return false;
                parent = value_shape.projectedType(graph, parent, left) orelse return error.UnsupportedAcquisition;
            }
            return true;
        }

        fn findValuePort(values: anytype, binding: @TypeOf(values[0].binding), path: []const Projection, kind: Property.Kind) ?@TypeOf(values[0]) {
            return @TypeOf(values[0]).view(values, binding, &.{}).get(path, kind);
        }

        fn lexicalOwner(binding: Graph.GlobalBindingId) !u32 {
            return Property.lexicalRegion(std.math.cast(u31, @intFromEnum(binding)) orelse return error.GraphTooLarge);
        }

        fn ownerBorrow(graph: *const Graph.GlobalSemanticGraph, snapshots: *const Snapshots, inputs: []const Port, argument: Site) !?ReferenceOperand {
            const place = Place.indirect(graph, snapshots, argument) orelse return null;
            const owner = ownerRegion(inputs, snapshots.aggregate_ports, place.binding) orelse return null;
            var view = place.via orelse ReferenceOperand.current(try lexicalOwner(place.binding));
            if (place.via != null and view.region != owner) return null;
            if (snapshots.evaluated(argument)) |saved| {
                // A fixed place can share custody across two arguments.
                // Each evaluation still observes its own version.
                if (view.region != owner) return error.UnsupportedProjection;
                view.observation = saved.leaf(&.{}, .generation_snapshot) orelse return error.UnsupportedProjection;
            }
            return view;
        }

        // A lexical region implies separation. Keep an exposed subtree
        // whole. A parent and its child must never receive separate,
        // disjoint identities.
        // Consuming a subvalue needs an independent occupancy, even if
        // nobody can observe its address. Only addressable places need a
        // generation, access grants and a lifetime.
        const PositionDemand = struct {
            path: []const Projection,
            address: bool = false,
        };

        const PlaceLayout = struct {
            graph: *const Graph.GlobalSemanticGraph,
            local: bool = false,
            allocator: std.mem.Allocator,
            paths: std.mem.Allocator,
            binding: Graph.GlobalBindingId,
            demands: []const PositionDemand,
            base: usize,
            start: usize,
            ports: *std.ArrayList(Property),
            values: *std.ArrayList(Port),

            pub fn visit(self: @This(), ty: Graph.GlobalTypeId, shape: value_shape.Shape, path: []const Projection) !bool {
                var selected = false;
                var exposed = false;
                var split = false;
                for (self.demands) |demand| {
                    const selection = demand.path;
                    const depth = @min(selection.len, path.len);
                    if (!sameProjectionPath(selection[0..depth], path[0..depth])) continue;
                    // Splitting a movable parent must cover its siblings too.
                    // Consuming that parent vacates every descendant.
                    if (selection.len <= path.len) {
                        selected = true;
                        exposed = exposed or demand.address;
                    } else split = true;
                }
                if (split) {
                    if (exposed or shape != .record or !value_shape.independentFields(self.graph, ty)) return error.UnsupportedProjection;
                    return true;
                }
                // A local already has a whole-value initialization fact.
                if (self.local and !selected) return false;
                // Without a borrow, only definite initialization matters.
                // Keep one bit per independently assignable leaf. A single
                // write to a parent commits all the leaves it covers.
                if (!selected and shape == .record and shape.record.len != 0) return true;
                const ordinal = self.base + (self.values.items.len - self.start);
                const region = Property.lexicalRegion(std.math.cast(u31, ordinal) orelse return error.GraphTooLarge);
                const property: Property = .{ .region = region, .kind = if (exposed) .generation else .value_occupied };
                if (exposed) {
                    try appendStoragePorts(self.allocator, self.ports, region, .lexical);
                    if (self.local) try self.ports.append(self.allocator, .{ .region = region, .kind = .shared });
                } else try self.ports.append(self.allocator, property);
                try self.values.append(self.allocator, .{
                    .binding = self.binding,
                    .projections = try self.paths.dupe(Projection, path),
                    .property = property,
                });
                return false;
            }
        };

        fn coveringPlace(layout: []const Port, binding: Graph.GlobalBindingId, path: []const Projection) ?Property {
            for (layout) |port| {
                if (port.binding != binding or !port.privatePosition() or port.projections.len > path.len) continue;
                if (sameProjectionPath(path[0..port.projections.len], port.projections)) return port.property;
            }
            return null;
        }

        fn plainOccupancy(layout: []const Port, binding: Graph.GlobalBindingId, path: []const Projection) ?Property {
            if (coveringPlace(layout, binding, path)) |property| return property;
            return (findValuePort(layout, binding, path, .local_control) orelse return null).property;
        }

        // Partitioned locals retain the root initialization bit. A use of any
        // subtree also needs the grants of every overlapping exposed position.
        fn accessPartition(allocator: std.mem.Allocator, graph: *const Graph.GlobalSemanticGraph, snapshots: *const Snapshots, binding: Graph.GlobalBindingId, path: []const Projection, site: Site, mode: enum { read, write, take }, sites: *Sites, operations: *std.ArrayList(effect_instruction.Instruction)) !bool {
            var partitioned = false;
            var covered = false;
            for (snapshots.local_places) |place| {
                if (place.binding != binding) continue;
                partitioned = true;
                if (!try pathsMayOverlap(graph, graph.binding(binding).ty, path, place.projections)) continue;
                covered = true;
                if (place.property.kind == .value_occupied) {
                    if (mode == .take) {
                        if (place.relativeTo(path) == null) return error.UnsupportedProjection;
                        try appendAccessCheck(allocator, sites, operations, site, DiagnosticSite.move_occupancy_step, booleanCheck(place.property.region, .value_occupied));
                        try operations.append(allocator, booleanWrite(place.property, false));
                    } else if (mode == .read or place.relativeTo(path) == null) {
                        try readPosition(allocator, place.property, site, sites, operations);
                    }
                    continue;
                }
                if (mode == .take) return error.UnsupportedProjection;
                const region = place.property.region;
                try appendAccessCheck(allocator, sites, operations, site, DiagnosticSite.shared_access_step, .{ .target = .{ .region = region, .kind = .shared }, .action = .{ .require = false } });
                try requireObservationAccess(allocator, .current(region), site, .{ .value = mode == .write }, sites, operations);
            }
            return if (mode == .take) covered else partitioned;
        }

        fn readPosition(allocator: std.mem.Allocator, position: Property, site: Site, sites: *Sites, operations: *std.ArrayList(effect_instruction.Instruction)) !void {
            if (position.kind == .generation)
                return requireObservationAccess(allocator, .current(position.region), site, .{ .value = false }, sites, operations);
            try appendAccessCheck(allocator, sites, operations, site, DiagnosticSite.read_occupancy_step, booleanCheck(position.region, position.kind));
        }

        // Both a local reference and a temporary argument select the
        // same carrier. A formal contributes its saved observation after
        // the input layout has been linked.
        fn addressSelection(graph: *const Graph.GlobalSemanticGraph, snapshots: *const Snapshots, address: Site, buffer: ProjectionBuffer) !?Snapshots.Selection {
            const base = try borrowRoot(graph, address, null, buffer);
            var selection: Snapshots.Selection = .{
                .base = base,
                .reverse = buffer.reverse.items,
                .source = null,
                .grant = if (isShare(graph, address)) .shared else .ordinary,
            };
            if (base == address) {
                if (buffer.reverse.items.len != 0) if (try projectedPlace(graph, buffer.allocator, snapshots, graph.node(address).content.address_of)) |position| {
                    selection.source = position;
                    selection.reverse = &.{};
                    return selection;
                };
                const root = try peelFields(graph, graph.node(address).content.address_of, null);
                const place = graph.node(root).content;
                if (place != .binding_use) return null;
                const region = ownerRegion(&.{}, snapshots.aggregate_ports, place.binding_use) orelse return null;
                if (!Property.isLexicalRegion(region)) return null;
                selection.source = .current(region);
                selection.resolveOwner(snapshots.aggregate_ports);
            }
            return selection;
        }

        fn projectedPlace(graph: *const Graph.GlobalSemanticGraph, allocator: std.mem.Allocator, snapshots: *const Snapshots, target: Site) !?ReferenceOperand {
            var path: std.ArrayList(Projection) = .empty;
            defer path.deinit(allocator);
            const binding = try structuralPlace(graph, allocator, target, &.{}, &path) orelse return null;
            const port = findValuePort(snapshots.aggregate_ports, binding, path.items, .generation) orelse return null;
            if (!Property.isLexicalRegion(port.property.region)) return null;
            return .{ .region = port.property.region, .observation = port.property };
        }

        fn resolveArgumentReference(graph: *const Graph.GlobalSemanticGraph, allocator: std.mem.Allocator, boundary: []const Port, snapshots: *const Snapshots, argument: Site, formal: Port, borrow: ?ReferenceOperand) !ReferenceOperand {
            if (borrow) |reference| {
                if (formal.projections.len == 0) return reference;
                if (formal.projections[0] == .dereference)
                    return throughMember(snapshots, boundary, reference, formal.projections[1..]);
            }
            if (snapshots.evaluated(argument) == null and formal.projections.len == 0 and graph.node(argument).content == .address_of and
                graph.node(graph.node(argument).content.address_of).content == .struct_field_access)
            {
                if (try projectedPlace(graph, allocator, snapshots, graph.node(argument).content.address_of)) |place| return place;
                const pointer = value_shape.describe(graph, graph.node(argument).ty orelse return error.UnsupportedBody);
                if (pointer != .reference) return error.UnsupportedBody;
                return resolveReference(graph, allocator, boundary, snapshots, try borrowFootprint(graph, argument, pointer.reference.mutability), &.{});
            }
            const operand = graph.node(argument).content;
            // Bind the reaching fields of an already evaluated address.
            // Their use is checked by the callee against the same snapshot.
            const captured = snapshots.evaluated(argument) != null;
            return resolveReferenceValue(graph, allocator, boundary, snapshots, argument, formal.projections, if (captured or borrow != null or operand == .move_value or operand == .struct_field_access) .checked else .unavailable);
        }

        fn resolveReference(graph: *const Graph.GlobalSemanticGraph, allocator: std.mem.Allocator, boundary: []const Port, snapshots: *const Snapshots, expression: Site, fields: []const Projection) !ReferenceOperand {
            return resolveReferenceValue(graph, allocator, boundary, snapshots, expression, fields, .unavailable);
        }
        const OwnerAccess = union(enum) {
            unavailable,
            checked,
            read: struct { sites: *Sites, operations: *std.ArrayList(effect_instruction.Instruction) },
        };

        fn resolveReferenceValue(graph: *const Graph.GlobalSemanticGraph, allocator: std.mem.Allocator, boundary: []const Port, snapshots: *const Snapshots, expression: Site, fields: []const Projection, owner: OwnerAccess) anyerror!ReferenceOperand {
            const reference = try resolveStoredObservation(graph, allocator, boundary, snapshots, expression, fields, owner) orelse return error.UnsupportedStorageEstablishment;
            // Whole-place operations cannot substitute the containing region.
            if (reference.projection != null) return error.UnsupportedBody;
            return reference;
        }

        fn storedPath(boundary: []const Port, snapshots: *const Snapshots, binding: Graph.GlobalBindingId, path: []const Projection) !?ReferenceOperand {
            if (storedReference(boundary, snapshots, binding, path)) |reference| return reference;
            for (path, 0..) |step, index| if (step == .dereference) {
                const root = storedReference(boundary, snapshots, binding, path[0..index]) orelse return error.UnsupportedProjection;
                return try throughMember(snapshots, boundary, root, path[index + 1 ..]);
            };
            return null;
        }

        fn storedReference(boundary: []const Port, snapshots: *const Snapshots, binding: Graph.GlobalBindingId, path: []const Projection) ?ReferenceOperand {
            const port = findValuePort(boundary, binding, path, .reference_origin) orelse
                findValuePort(boundary, binding, path, .generation) orelse
                findValuePort(snapshots.aggregate_ports, binding, path, .reference_origin) orelse return null;
            const region = port.property.region;
            return .{
                .region = region,
                .observation = .{ .region = region, .kind = .generation_snapshot },
                .bundle_region = if (port.property.kind == .reference_origin) region else null,
            };
        }

        // A projected address names a subtree. Only an exact projection
        // can supply its contents. An interior footprint grants access only.
        fn relativeMember(snapshots: *const Snapshots, boundary: []const Port, root: ReferenceOperand, path: []const Projection) !*const layout_ports.Member {
            const relative = if (root.projection) |projection| blk: {
                if (!projection.exact) return error.UnsupportedProjection;
                const parent = projection.member orelse return error.InvalidInterface;
                if (path.len == 0) return parent;
                break :blk try std.mem.concat(snapshots.arena, Projection, &.{ parent.path, path });
            } else path;
            return layout_ports.Member.create(snapshots.arena, boundary, snapshots.aggregate_ports, relative);
        }

        // A path through an evaluated reference reads the reaching field
        // of its target. It never follows the initializer of the pointer.
        fn throughMember(snapshots: *const Snapshots, boundary: []const Port, root: ReferenceOperand, path: []const Projection) !ReferenceOperand {
            const member = try relativeMember(snapshots, boundary, root, path);
            if (root.originProperty() == null) {
                // Use the same exact place as the disposition proof. The
                // identity of the field's own referent is still symbolic.
                const slot = member.resolve(root.selection(), .reference_origin) orelse return error.UnsupportedProjection;
                var loaded: ReferenceOperand = switch (slot.kind) {
                    .reference_origin => .stored(slot.region),
                    .generation => .{ .region = slot.region, .observation = .{ .region = slot.region, .kind = .generation_snapshot } },
                    else => return error.UnsupportedProjection,
                };
                loaded.through = member.next;
                return loaded;
            }
            var result = root;
            result.projection = null;
            result.through = if (root.through) |prefix| try prefix.followedBy(snapshots.arena, member) else member;
            return result;
        }

        // A physical address literal initializes bytes but carries no proof
        // of a live region. Copies must preserve that absence and overwrite
        // any old evidence. Only transport can accept an absent observation.
        fn resolveStoredObservation(graph: *const Graph.GlobalSemanticGraph, allocator: std.mem.Allocator, boundary: []const Port, snapshots: *const Snapshots, expression: Site, fields: []const Projection, owner: OwnerAccess) !?ReferenceOperand {
            var reverse: std.ArrayList(Projection) = .empty;
            defer reverse.deinit(allocator);
            var current = expression;
            // Formal and expression projections form one path to the leaf.
            try reverse.appendSlice(allocator, fields);
            std.mem.reverse(Projection, reverse.items);
            while (true) if (snapshots.evaluated(current)) |value| {
                std.mem.reverse(Projection, reverse.items);
                if (reverse.items.len == 0) if (value.place) |region| return .{
                    .region = region,
                    .observation = value.leaf(&.{}, .generation_snapshot) orelse return error.InvalidInterface,
                };
                if (value.leaf(reverse.items, .reference_origin)) |origin| return ReferenceOperand.stored(origin.region);
                for (reverse.items, 0..) |step, index| if (step == .dereference) {
                    const source = value.leaf(reverse.items[0..index], .reference_origin) orelse return error.UnsupportedProjection;
                    return try throughMember(snapshots, boundary, .stored(source.region), reverse.items[index + 1 ..]);
                };
                return error.UnsupportedBody;
            } else switch (graph.node(current).content) {
                .address_of => |target| {
                    // A callee's first dereference of an explicit address
                    // selects the caller's place. Remaining projections
                    // select its stored value, preserving its own snapshot.
                    if (reverse.pop()) |step| {
                        if (step != .dereference) return error.UnsupportedBody;
                        current = target;
                        continue;
                    }
                    if (try projectedPlace(graph, allocator, snapshots, target)) |place| return place;
                    if (try addressSelection(graph, snapshots, current, .{ .allocator = allocator, .reverse = &reverse })) |address| {
                        const local = address.base == current;
                        var root = address.source orelse try resolveReferenceValue(graph, allocator, boundary, snapshots, address.base, &.{}, .checked);
                        if (reverse.items.len == 0) return root;
                        var container = if (local)
                            graph.node(try peelFields(graph, target, null)).ty orelse return error.UnsupportedProjection
                        else
                            value_shape.projectedType(graph, graph.node(address.base).ty orelse return error.UnsupportedProjection, .dereference) orelse return error.UnsupportedProjection;
                        std.mem.reverse(Projection, reverse.items);
                        var owned: usize = 0;
                        for (reverse.items, 1..) |step, depth| {
                            switch (step) {
                                .field => if (!value_shape.independentFields(graph, container)) return error.UnsupportedProjection,
                                .dynamic_index => if (!value_shape.isPlainValue(graph, container)) return error.UnsupportedProjection,
                                else => return error.UnsupportedProjection,
                            }
                            container = value_shape.projectedType(graph, container, step) orelse return error.UnsupportedProjection;
                            if (value_shape.containsCustody(graph, container)) owned = depth;
                        }
                        const exact = owned == reverse.items.len;
                        if (!exact and !value_shape.isPlainValue(graph, container)) return error.UnsupportedProjection;
                        root.projection = .{
                            .member = if (owned == 0) null else try layout_ports.Member.create(snapshots.arena, boundary, snapshots.aggregate_ports, reverse.items[0..owned]),
                            .exact = exact,
                        };
                        return root;
                    }
                    const place = graph.node(target).content;
                    if (place != .binding_use) return error.UnsupportedBody;
                    if (try ownerBorrow(graph, snapshots, boundary, current)) |borrow| return borrow;
                    const region = lexicalBindingRegion(snapshots, place.binding_use) orelse return error.UnsupportedBody;
                    return .{ .region = region, .observation = .{ .region = region, .kind = .generation } };
                },
                .dereference => |load| {
                    try reverse.append(allocator, .dereference);
                    current = load.pointer;
                },
                .struct_field_access => |field| {
                    try reverse.append(allocator, .{ .field = field.field_index });
                    current = field.value;
                },
                .function_call => |call| {
                    if (reverse.items.len != 0 or call.callee_value != null) return error.UnsupportedBody;
                    const copy = referenceCopyOperand(graph, call) orelse return error.UnsupportedBody;
                    current = copy.source;
                    // A representation view retains the source's footprint
                    // and version. Casting it back cannot recover evidence
                    // of a typed whole place for a later refers_to proof.
                    if (!copy.whole) {
                        var view = try resolveStoredObservation(graph, allocator, boundary, snapshots, current, &.{}, owner) orelse return null;
                        if (view.projection) |*p| {
                            p.exact = false;
                        } else view.projection = .{ .member = null, .exact = false };
                        return view;
                    }
                },
                .move_value => |source| {
                    // Evaluation has already consumed the source. A move
                    // preserves the path to its stored observations. Only
                    // taking through a pointer changes the base place.
                    if (owner != .checked) return error.UnsupportedBody;
                    if (graph.node(source).content != .dereference) {
                        current = source;
                        continue;
                    }
                    const place = try Place.moved(graph, snapshots, current);
                    std.mem.reverse(Projection, reverse.items);
                    return storedReference(boundary, snapshots, place.binding, reverse.items) orelse error.UnsupportedBody;
                },
                .choice_literal, .struct_value_literal => {
                    if (reverse.items.len == 0) {
                        const ty = graph.node(current).ty orelse return error.UnsupportedBody;
                        if (value_shape.Value.fromType(graph, ty).carries_address) return null;
                        return error.UnsupportedBody;
                    }
                    current = try ValueSource.child(graph, current, reverse.pop().?) orelse return null;
                },
                .binding_use => |binding| {
                    std.mem.reverse(Projection, reverse.items);
                    if (value_shape.transport(graph, graph.binding(binding).ty).movesOwner()) switch (owner) {
                        .unavailable => return error.UnsupportedBody,
                        .checked => {},
                        .read => |read| {
                            const region = ownerRegion(boundary, snapshots.aggregate_ports, binding) orelse return error.UnsupportedBody;
                            try requireOwner(allocator, graph, boundary, snapshots.aggregate_ports, binding, region, reverse.items, expression, .read, read.sites, read.operations);
                        },
                    };
                    return try storedPath(boundary, snapshots, binding, reverse.items) orelse error.UnsupportedBody;
                },
                else => return error.UnsupportedBody,
            };
        }

        fn referenceCopyOperand(graph: *const Graph.GlobalSemanticGraph, call: @FieldType(Graph.Node.Content, "function_call")) ?struct { source: Site, whole: bool } {
            if (call.callee_value != null) return null;
            const function = graph.function(call.callee);
            const registry = @import("../primitives/registry.zig");
            const transfer = registry.forPrimitive(function.safety_primitive);
            const accesses = registry.memoryAccesses(function.safety_primitive) orelse return null;
            if ((transfer.value != .reference_copy and transfer.value != .reference_view) or transfer.required_live_inputs.len != 0 or accesses.len != 0) return null;
            const storage = registry.referenceStorage(graph, function);
            if (storage == .unknown) return null;
            const arguments = selectedCallArguments(graph, call.input, function.input) catch return null;
            return if (arguments.len == 1) .{ .source = arguments[0].value, .whole = storage == .whole } else null;
        }

        fn referenceCopyBinding(graph: *const Graph.GlobalSemanticGraph, value: Site) ?Graph.GlobalBindingId {
            const projection = callProjection(graph, value);
            if (projection.index != 0) return null;
            const node = graph.node(projection.site).content;
            if (node != .function_call) return null;
            const copy = referenceCopyOperand(graph, node.function_call) orelse return null;
            if (!copy.whole) return null;
            return forwardedBinding(graph, copy.source) catch null;
        }

        fn referencePorts(region: u32) [3]Property {
            return .{
                .{ .region = region, .kind = .reference_origin },
                .{ .region = region, .kind = .generation_snapshot },
                .{ .region = region, .kind = .backing_valid },
            };
        }

        const ValueFact = enum { boolean, choice_tag, initialization, reference, owner };

        fn valueFact(graph: *const Graph.GlobalSemanticGraph, ty: Graph.GlobalTypeId) ?ValueFact {
            if (@intFromEnum(ty) >= graph.types.items.len) return null;
            const value = value_shape.Value.fromType(graph, ty);
            if (value.requires_custody or value.observesStorage()) return null;
            if (@import("../global/types.zig").isBuiltin(graph, ty, .Bool)) return .boolean;
            if (@import("../global/c_abi.zig").isFunctionPointer(graph, ty)) return .initialization;
            if (value_shape.plainBinaryChoice(graph, ty) != null) return .choice_tag;
            if (!value_shape.isPlainValue(graph, ty)) return null;
            return .initialization;
        }

        fn guardInstruction(property: Property, expected: bool) effect_instruction.Instruction {
            return .{ .operation = .{ .property = .{ .target = property, .action = .{ .require = expected } } } };
        }

        fn plainProjectedChoice(graph: *const Graph.GlobalSemanticGraph, expression: Site) bool {
            const node = graph.node(expression);
            const ty = node.ty orelse return false;
            return node.content == .struct_field_access and variantCount(graph, ty) > 0 and value_shape.isPlainValue(graph, ty);
        }

        fn choicePredicate(graph: *const Graph.GlobalSemanticGraph, expression: Site, snapshots: *const Snapshots, locals: *const std.AutoHashMapUnmanaged(Graph.GlobalBindingId, u32), inputs: []const Port, ports: []const Property) !?Property {
            if (snapshots.values.get(.{ .consumer = null, .expression = expression })) |value| return value.property;
            if (plainProjectedChoice(graph, expression)) return null;
            return ports[try switchCoordinate(graph, expression, locals, inputs)];
        }

        // Reading a lexical tag has no intervening effects between tests
        // in the unmatched chain. Other scrutinees need a captured value.
        fn switchCoordinate(graph: *const Graph.GlobalSemanticGraph, expression: Site, locals: *const std.AutoHashMapUnmanaged(Graph.GlobalBindingId, u32), inputs: []const Port) !u32 {
            const node = graph.node(expression);
            const ty = node.ty orelse return error.UnsupportedBody;
            if (node.content != .binding_use or valueFact(graph, ty) != .choice_tag) return error.UnsupportedBody;
            return choiceCoordinate(locals, inputs, node.content.binding_use) orelse error.UnsupportedBody;
        }

        fn choiceCoordinate(locals: *const std.AutoHashMapUnmanaged(Graph.GlobalBindingId, u32), inputs: []const Port, binding: Graph.GlobalBindingId) ?u32 {
            if (locals.get(binding)) |coordinate| return coordinate;
            for (inputs, 0..) |formal, coordinate| {
                if (formal.binding == binding and formal.property.kind == .control) return @intCast(coordinate);
            }
            return null;
        }

        fn literalVariant(graph: *const Graph.GlobalSemanticGraph, site: Site) !u32 {
            const literal = graph.node(site).content.choice_literal;
            const variants = @import("../global/types.zig").variants(graph, literal.choice_type) orelse return error.UnsupportedBody;
            const index = @intFromEnum(literal.variant);
            if (index < variants.start or index - variants.start >= variants.len) return error.InvalidInterface;
            return index - variants.start;
        }

        fn choiceTag(graph: *const Graph.GlobalSemanticGraph, ty: Graph.GlobalTypeId, variant: Graph.GlobalVariantId) !bool {
            const variants = @import("../global/types.zig").variants(graph, ty) orelse return error.UnsupportedBody;
            const index = @intFromEnum(variant);
            if (variants.len != 2 or index < variants.start or index - variants.start >= 2)
                return error.UnsupportedBody;
            return index != variants.start;
        }

        // Boundary discovery is speculative. Reachable calls report their
        // own unsupported effects when the flow is lowered.
        fn discoverFlow(self: *Publisher, function: Graph.GlobalFunctionId) anyerror!?*const FunctionEffects {
            const previous = self.failure;
            const publication = self.inferFlow(function) catch |err| {
                // Keep the callee location for failures that escape discovery.
                if (unsupportedFlow(err) == null) return err;
                self.failure = previous;
                return null;
            };
            self.failure = previous;
            return publication;
        }

        fn appendReceiptPort(
            comptime kind: Property.Kind,
            allocator: std.mem.Allocator,
            binding: anytype,
            path: []const Projection,
            next_region: *usize,
            ports: *std.ArrayList(Property),
            values: *std.ArrayList(layout_ports.ValuePort(@TypeOf(binding))),
        ) !void {
            comptime std.debug.assert(kind.isReceipt());
            if (findValuePort(values.items, binding, path, kind) != null) return;
            const region = std.math.cast(u30, next_region.*) orelse return error.GraphTooLarge;
            next_region.* += 1;
            const property: Property = .{ .region = region, .kind = kind };
            try ports.append(allocator, property);
            try values.append(allocator, .{ .binding = binding, .property = property, .projections = path });
        }

        // A projection stops at the first stored value. Remaining steps
        // name its local ports, independent of the destination's path.
        const ValueSource = struct {
            site: Site,
            path: []const Projection,

            fn child(graph: *const Graph.GlobalSemanticGraph, site: Site, step: Projection) !?Site {
                return switch (graph.node(site).content) {
                    .choice_literal => |choice| if (step != .variant)
                        error.InvalidInterface
                    else if (step.variant == try literalVariant(graph, site))
                        choice.payload
                    else
                        null,
                    .struct_value_literal => try literalField(graph, site, step),
                    else => error.InvalidInterface,
                };
            }

            fn property(source: ValueSource, allocator: std.mem.Allocator, graph: *const Graph.GlobalSemanticGraph, boundary: []const Port, snapshots: *const Snapshots, kind: Property.Kind) !Property {
                var fields: std.ArrayList(Projection) = .empty;
                defer fields.deinit(allocator);
                var path = if (kind.isCustody()) custodyPath(source.path) else source.path;
                const unsupported = if (kind == .acquisition_receipt) error.UnsupportedAcquisition else error.UnsupportedBody;
                if (snapshots.evaluated(source.site)) |value| {
                    if (path.len != 0 and path[0] == .dereference) return error.UnsupportedProjection;
                    return value.leaf(path, kind.valueKind()) orelse unsupported;
                }
                const selected = if (path.len != 0 and path[0] == .dereference) Place.indirect(graph, snapshots, source.site) else null;
                const place: Place = if (graph.node(source.site).content == .move_value)
                    try Place.moved(graph, snapshots, source.site)
                else if (selected) |target| via: {
                    path = path[1..];
                    break :via target;
                } else structural: {
                    const binding = try structuralPlace(graph, allocator, source.site, path, &fields) orelse return unsupported;
                    path = fields.items;
                    break :structural .{ .binding = binding };
                };
                return place.property(boundary, snapshots.aggregate_ports, path, kind) orelse return unsupported;
            }
        };

        fn literalField(graph: *const Graph.GlobalSemanticGraph, site: Site, projection: Projection) !Site {
            const node = graph.node(site);
            if (node.content != .struct_value_literal or projection != .field) return error.UnsupportedBody;
            const literal = node.content.struct_value_literal;
            const fields = value_shape.describe(graph, node.ty orelse return error.UnsupportedBody).literalFields() orelse return error.UnsupportedBody;
            if (projection.field >= fields.len or literal.fields.len != fields.len) return error.UnsupportedBody;
            const name = graph.fields.items[fields.start + projection.field].name;
            return @import("../global/record_literals.zig").suppliedField(graph, literal, projection.field, graph.text(name)) orelse error.UnsupportedBody;
        }

        // A private field has its own occupancy. Consuming it leaves
        // the reaching snapshot available for substitution into the
        // destination. An indirect load instead checks the selected place.
        fn accessValue(allocator: std.mem.Allocator, graph: *const Graph.GlobalSemanticGraph, boundary: []const Port, snapshots: *const Snapshots, expression: Site, mode: enum { read, take }, sites: *Sites, operations: *std.ArrayList(effect_instruction.Instruction)) anyerror!void {
            if (mode == .read and snapshots.evaluated(expression) != null) return;
            var path: std.ArrayList(Projection) = .empty;
            defer path.deinit(allocator);
            const storage = try StorageOperand.resolvePlace(graph, expression, .{ .allocator = allocator, .reverse = &path });
            if (storage == .indirect) {
                if (mode == .take) return error.UnsupportedProjection;
                return requireStorageAccess(allocator, graph, boundary, snapshots, storage.indirect, expression, .read, sites, operations);
            }
            const base = graph.node(storage.direct).content;
            const take = mode == .take;
            if (base != .binding_use) return if (take) error.UnsupportedBody else {};
            const binding = base.binding_use;
            const ty = graph.binding(binding).ty;
            std.mem.reverse(Projection, path.items);
            if (try accessPartition(allocator, graph, snapshots, binding, path.items, expression, if (take) .take else .read, sites, operations))
                return;
            if (take) return error.UnsupportedProjection;
            for (snapshots.aggregate_ports) |leaf| {
                if (leaf.binding != binding or leaf.projections.len == 0) continue;
                if (leaf.property.kind != .local_control and !leaf.privatePosition()) continue;
                if (!try pathsMayOverlap(graph, ty, path.items, leaf.projections)) continue;
                // A result has one current occupancy per position. Its
                // public bit is produced only at normal exit.
                if (leaf.property.kind == .local_control and coveringPlace(snapshots.aggregate_ports, binding, leaf.projections) != null) continue;
                try readPosition(allocator, leaf.property, expression, sites, operations);
            }
        }

        const Transition = struct {
            openings: []const DomainOpening = &.{},
            effect: ?EffectSummary = null,
            target: usize,
            call_transition: ?EffectSummary.CallTransition = null,
            accesses: []const effect_instruction.Instruction = &.{},
        };

        // A non-retaining use observes the address and each explicit
        // restriction. It neither dereferences the bytes nor transfers custody.
        fn requireAddressUse(
            allocator: std.mem.Allocator,
            graph: *const Graph.GlobalSemanticGraph,
            boundary: []const Port,
            snapshots: *const Snapshots,
            operand: Site,
            sites: *Sites,
            operations: *std.ArrayList(effect_instruction.Instruction),
        ) anyerror!void {
            const projection = callProjection(graph, operand);
            const node = graph.node(projection.site).content;
            if (node == .function_call and node.function_call.callee_value == null) {
                const callee = graph.function(node.function_call.callee);
                if (callee.safety_primitive != .depend_on or projection.index != 0) return error.UnsupportedBody;
                const arguments = try selectedCallArguments(graph, node.function_call.input, callee.input);
                if (arguments.len != 2) return error.InvalidInterface;
                try requireAddressUse(allocator, graph, boundary, snapshots, arguments[0].value, sites, operations);
                _ = try observeReference(allocator, graph, boundary, snapshots, arguments[1].value, operand, sites, operations);
                return;
            }
            _ = try observeReference(allocator, graph, boundary, snapshots, operand, operand, sites, operations);
        }

        fn requireCustody(allocator: std.mem.Allocator, selected: ?Snapshots.Slot, property: Property, expected: bool, site: Site, step: u32, sites: *Sites, operations: *std.ArrayList(effect_instruction.Instruction)) !void {
            // Only the observed owner follows the selection. Intersecting
            // ancestors and descendants retain their own obligations.
            if (selected) |slot| if (slot.selection) |selection| if (selection.owner) |owner| {
                if (owner.region == property.region) {
                    return operations.append(allocator, .{ .operation = .{ .access_observation = .{
                        .source = .stored(slot.region),
                        .use = .{ .available = .{
                            .kind = property.kind,
                            .expected = expected,
                            .diagnostic = try recordDiagnostic(allocator, sites, site, step),
                        } },
                    } } });
                }
            };
            try appendAccessCheck(allocator, sites, operations, site, step, .{
                .target = property,
                .action = .{ .require_available = expected },
            });
        }

        const Scope = enum { place, value, overwrite };

        // A stored reference need not name its target until composition.
        // Generate requirements on relative fields, never on a list of
        // possible destinations or on the owner of the reference slot.
        const MemberDemand = struct {
            graph: *const Graph.GlobalSemanticGraph,
            allocator: std.mem.Allocator,
            snapshots: *const Snapshots,
            boundary: []const Port,
            source: ReferenceOperand,
            ty: Graph.GlobalTypeId,
            access: []const Projection,
            scope: Scope,
            site: Site,
            step: u32,
            sites: *Sites,
            operations: *Instructions,

            pub fn visit(d: @This(), ty: Graph.GlobalTypeId, shape: value_shape.Shape, path: []const Projection) !bool {
                if (d.scope == .place and path.len > d.access.len) return false;
                if (!try pathsMayOverlap(d.graph, d.ty, d.access, path)) return false;
                if (path.len != 0 and path[path.len - 1] == .field and value_shape.containsCustody(d.graph, ty)) {
                    const member = try layout_ports.Member.create(d.snapshots.arena, d.boundary, d.snapshots.aggregate_ports, path);
                    try d.operations.append(d.allocator, .{ .operation = .{ .access_observation = .{
                        .source = d.source,
                        .use = .{ .available = .{
                            .kind = .value_custody,
                            .member = member,
                            .expected = true,
                            .diagnostic = try recordDiagnostic(d.allocator, d.sites, d.site, d.step),
                        } },
                    } } });
                }
                if ((shape == .array or shape == .choice) and value_shape.containsCustody(d.graph, ty)) return error.UnsupportedProjection;
                if (shape != .record or value_shape.Value.fromType(d.graph, ty).carries_address) return false;
                if (d.scope == .overwrite and @import("../global/types.zig").receiptKind(d.graph, ty) != null)
                    return error.UnsupportedProjection;
                return true;
            }
        };

        // A whole-slot occupancy proof does not cover a subobject consumed
        // through its owner. Only intersecting custody paths constrain a use.
        fn requireIntact(scope: Scope, allocator: std.mem.Allocator, graph: *const Graph.GlobalSemanticGraph, boundary: []const Port, selected: ?Snapshots.Slot, binding: Graph.GlobalBindingId, path: []const Projection, site: Site, step: u32, sites: *Sites, operations: *std.ArrayList(effect_instruction.Instruction)) !void {
            const ty = graph.binding(binding).ty;
            const indirect = value_shape.describe(graph, ty) == .reference;
            const child = if (indirect) value_shape.projectedType(graph, ty, .dereference) orelse return error.UnsupportedBody else ty;
            for (boundary) |leaf| {
                if (scope == .overwrite and leaf.property.kind.isReceipt()) {
                    const field = leaf.memberPath(binding, indirect) orelse continue;
                    if (try pathsMayOverlap(graph, child, path, field))
                        try appendAccessCheck(allocator, sites, operations, site, DiagnosticSite.receipt_vacancy_step, .{
                            .target = leaf.property,
                            .action = .{ .require_available = false },
                        });
                    continue;
                }
                const member = leaf.ownedPath(binding, indirect) orelse continue;
                // A place can still host a domain after some of its children
                // have moved. Only it and its enclosing owners need to exist.
                if (scope == .place and member.len > path.len) continue;
                // An unselected variant carries no positive custody obligation.
                // Its fields are checked on the extracted owner instead.
                if (!indirect and conditionalMember(member)) continue;
                if (!try pathsMayOverlap(graph, child, path, member)) continue;
                try requireCustody(allocator, selected, leaf.property, true, site, step, sites, operations);
            }
        }

        fn storageWrite(allocator: std.mem.Allocator, sites: *Sites, site: Site, reference: ReferenceOperand, kind: enum { whole, projected, initialize }, operands: []const effect_instruction.Instruction) !effect_instruction.Instruction {
            return .{ .operation = .{ .access_observation = .{
                .source = reference,
                .use = .{ .write = .{
                    .validation = try observationValidation(allocator, site, .write, sites),
                    .operands = operands,
                    .authority = try recordDiagnostic(allocator, sites, site, DiagnosticSite.write_authority_step),
                    .mode = switch (kind) {
                        .whole => .whole,
                        .projected => .{ .projected = try recordDiagnostic(allocator, sites, site, DiagnosticSite.write_occupancy_step) },
                        .initialize => .{ .initialize = try recordDiagnostic(allocator, sites, site, DiagnosticSite.cleanup_retirement_step) },
                    },
                } },
            } } };
        }

        const PlaceWrites = struct {
            positions: []const Port,
            anchors: []const Port = &.{},
        };

        fn commitPlaces(allocator: std.mem.Allocator, graph: *const Graph.GlobalSemanticGraph, places: PlaceWrites, binding: Graph.GlobalBindingId, prefix: []const Projection, site: Site, sites: *Sites, operations: *std.ArrayList(effect_instruction.Instruction)) !void {
            for (places.anchors) |place| {
                if (place.binding != binding or place.relativeTo(prefix) == null) continue;
                // The aggregate already checked the write. Only the version
                // of each covered reference slot changes, never its target.
                try operations.append(allocator, .{ .operation = .{ .property = .{ .target = place.property, .action = .fresh } } });
                try operations.append(allocator, booleanWrite(.{ .region = place.property.region, .kind = .backing_valid }, true));
            }
            for (places.positions) |place| {
                if (place.binding != binding or place.relativeTo(prefix) == null) continue;
                if (place.property.kind == .value_occupied) {
                    try operations.append(allocator, booleanWrite(place.property, true));
                    continue;
                }
                if (graph.node(site).content == .binding_declaration) {
                    const region = place.property.region;
                    try operations.appendSlice(allocator, &startLexicalStorage(region, graph.binding(binding).mutability != .constant));
                    try operations.append(allocator, booleanWrite(.{ .region = region, .kind = .occupancy }, true));
                    try operations.append(allocator, clearStorageCustody(region));
                    continue;
                }
                const reference = ReferenceOperand.current(place.property.region);
                try operations.append(allocator, try storageWrite(allocator, sites, site, reference, .whole, &.{}));
            }
        }

        fn sharingRegion(graph: *const Graph.GlobalSemanticGraph, allocator: std.mem.Allocator, snapshots: *const Snapshots, target: Site) !u32 {
            const node = graph.node(target).content;
            if (node == .binding_use) {
                const slot = snapshots.coordinates.get(node.binding_use) orelse return error.UnsupportedSharing;
                if (slot.shareable) return slot.region;
            } else if (try projectedPlace(graph, allocator, snapshots, target)) |position| {
                for (snapshots.local_places) |place| if (place.property.region == position.region) return position.region;
            }
            return error.UnsupportedSharing;
        }

        fn isShare(graph: *const Graph.GlobalSemanticGraph, site: Site) bool {
            const node = graph.node(site);
            if (node.content != .address_of) return false;
            const ty = graph.semanticType(node.ty orelse return false);
            return ty == .pointer and ty.pointer.mutability == .concurrent;
        }

        // Sharing suspends the ordinary grants. A missing grant by
        // itself cannot authorize recovery (it may be an execution loan).
        // Both transitions retire aliases without moving the payload.
        fn transitionSharing(allocator: std.mem.Allocator, region: u32, site: Site, share: bool, sites: *Sites, ops: *std.ArrayList(effect_instruction.Instruction)) !void {
            const mode: Property = .{ .region = region, .kind = .shared };
            try appendAccessCheck(allocator, sites, ops, site, if (share) DiagnosticSite.shared_access_step else DiagnosticSite.recovery_step, .{
                .target = mode,
                .action = .{ .require = !share },
            });
            try appendAccessCheck(allocator, sites, ops, site, DiagnosticSite.read_backing_step, booleanCheck(region, .backing_valid));
            try appendAccessCheck(allocator, sites, ops, site, DiagnosticSite.read_occupancy_step, booleanCheck(region, .occupancy));
            for ([_]Property.Kind{ .read_authority, .authority }) |kind| {
                const grant: Property = .{ .region = region, .kind = kind };
                try appendAccessCheck(allocator, sites, ops, site, if (share) DiagnosticSite.write_authority_step else DiagnosticSite.recovery_step, .{
                    .target = grant,
                    .action = .{ .require = share },
                });
                try ops.append(allocator, booleanWrite(grant, !share));
            }
            try ops.append(allocator, booleanWrite(mode, share));
            try ops.append(allocator, .{ .operation = .{ .property = .{
                .target = .{ .region = region, .kind = .generation },
                .action = .fresh,
            } } });
        }

        fn requireLocalGrant(allocator: std.mem.Allocator, sites: *Sites, ops: *std.ArrayList(effect_instruction.Instruction), site: Site, snapshots: *const Snapshots, region: u32, access: enum { read, write }) !void {
            if (Property.isLexicalRegion(region)) {
                if (snapshots.coordinates.get(@enumFromInt(Property.lexicalOrdinal(region)))) |slot| {
                    if (slot.shareable and slot.region == region)
                        try appendAccessCheck(allocator, sites, ops, site, DiagnosticSite.shared_access_step, .{ .target = .{ .region = region, .kind = .shared }, .action = .{ .require = false } });
                }
            }
            try ops.append(allocator, try placeGrant(allocator, sites, site, region, if (access == .read) .read else .write));
        }

        fn placeGrant(allocator: std.mem.Allocator, sites: *Sites, site: Site, region: u32, access: enum { read, write }) !effect_instruction.Instruction {
            const write = access == .write;
            return .{
                .operation = .{ .property = booleanCheck(region, if (write) .authority else .read_authority) },
                .diagnostic = try recordDiagnostic(allocator, sites, site, if (write) DiagnosticSite.write_authority_step else DiagnosticSite.read_authority_step),
            };
        }

        fn requireOwner(allocator: std.mem.Allocator, graph: *const Graph.GlobalSemanticGraph, boundary: []const Port, values: []const Port, binding: Graph.GlobalBindingId, region: u32, path: []const Projection, site: Site, use: enum { read, write, move, destroy }, sites: *Sites, operations: *std.ArrayList(effect_instruction.Instruction)) !void {
            const step: u32 = switch (use) {
                .read => DiagnosticSite.read_occupancy_step,
                .write => DiagnosticSite.write_occupancy_step,
                .move => DiagnosticSite.move_occupancy_step,
                .destroy => DiagnosticSite.destroy_occupancy_step,
            };
            const occupied = ownerPorts(region)[1];
            if (occupied.kind == .occupancy)
                try operations.append(allocator, try placeGrant(allocator, sites, site, region, if (use == .read) .read else .write));
            try appendAccessCheck(allocator, sites, operations, site, step, booleanCheck(region, occupied.kind));
            try requireIntact(if (use == .write) .overwrite else .value, allocator, graph, boundary, null, binding, path, site, step, sites, operations);
            try requireIntact(if (use == .write) .overwrite else .value, allocator, graph, values, null, binding, path, site, step, sites, operations);
        }

        fn requireStorageAccess(
            allocator: std.mem.Allocator,
            graph: *const Graph.GlobalSemanticGraph,
            boundary: []const Port,
            snapshots: *const Snapshots,
            pointer: Site,
            site: Site,
            mode: StorageAccess,
            sites: *Sites,
            operations: *std.ArrayList(effect_instruction.Instruction),
        ) !void {
            var path: std.ArrayList(Projection) = .empty;
            defer path.deinit(allocator);
            const capture: ProjectionBuffer = .{ .allocator = allocator, .reverse = &path };
            const base = if (mode == .observe)
                try borrowRoot(graph, pointer, null, capture)
            else blk: {
                _ = try StorageOperand.resolvePlace(graph, site, capture);
                break :blk try borrowRoot(graph, pointer, .read_only, capture);
            };
            try accessValue(allocator, graph, boundary, snapshots, base, .read, sites, operations);
            const reference = try resolveReferenceBase(graph, allocator, boundary, snapshots, base, sites, operations);
            const ty = graph.node(base).ty orelse return error.UnsupportedBody;
            const child = value_shape.projectedType(graph, ty, .dereference) orelse return error.UnsupportedBody;
            std.mem.reverse(Projection, path.items);
            if (mode == .observe) {
                // A footprint can authorize traversal, but cannot stand in
                // for the identity of a subobject used as the domain.
                var domain = reference;
                if (mode.observe != null and path.items.len != 0)
                    domain.projection = .{ .member = try relativeMember(snapshots, boundary, reference, path.items) };
                try operations.append(allocator, .{ .operation = .{ .access_observation = .{
                    .source = domain,
                    .witness = if (mode.observe) |use| try use.bind(domain, site) else null,
                    .use = .{ .observe = try observationValidation(allocator, base, .read, sites) },
                } } });
                // Metadata requires a live owner, even when a fresh address
                // observes the current generation of a vacated position.
                // Its children may already have moved out.
                if (value_shape.containsCustody(graph, child)) try operations.append(allocator, .{
                    .operation = .{ .access_observation = .{
                        .source = reference,
                        .use = .{ .available = .{
                            .kind = .custody,
                            .expected = true,
                            .diagnostic = try recordDiagnostic(allocator, sites, site, DiagnosticSite.domain_required_step),
                        } },
                    } },
                });
                if (path.items.len == 0) return;
            } else try requireObservationAccess(allocator, reference, site, .{ .value = mode == .write or mode == .borrow_mut }, sites, operations);
            const diagnostic: u32 = if (mode == .observe) DiagnosticSite.domain_required_step else DiagnosticSite.read_occupancy_step;
            const scope: Scope = switch (mode) {
                .observe => .place,
                .read, .borrow_mut => .value,
                .write => .overwrite,
            };
            if (value_shape.describe(graph, child) == .record and value_shape.containsCustody(graph, child))
                try value_shape.walk(graph, child, allocator, MemberDemand{
                    .allocator = allocator,
                    .graph = graph,
                    .snapshots = snapshots,
                    .boundary = boundary,
                    .source = reference,
                    .access = path.items,
                    .ty = child,
                    .scope = scope,
                    .site = site,
                    .step = diagnostic,
                    .sites = sites,
                    .operations = operations,
                });
        }

        fn requireObservationAccess(
            allocator: std.mem.Allocator,
            reference: ReferenceOperand,
            site: ?Site,
            demand: union(enum) { address, value: bool, backing_write, retire, opaque_slot: struct { inputs: []const u32, witness: ?*const Witness } },
            sites: *Sites,
            operations: *std.ArrayList(effect_instruction.Instruction),
        ) !void {
            const writable = switch (demand) {
                .address => false,
                .value => |write| write,
                .backing_write, .retire, .opaque_slot => true,
            };
            const requires_value = demand == .value;
            const validation = try observationValidation(allocator, site, if (writable and !requires_value) .write else .read, sites);
            try operations.append(allocator, .{ .operation = .{ .access_observation = .{
                .witness = if (demand == .opaque_slot) demand.opaque_slot.witness else null,
                .checked_inputs = switch (demand) {
                    .opaque_slot => |slot| slot.inputs,
                    .retire => if (reference.originProperty() != null) &.{} else null,
                    else => null,
                },
                .source = reference,
                .use = .{ .read = .{
                    .validation = validation,
                    .authority = try recordDiagnostic(allocator, sites, site, DiagnosticSite.read_authority_step),
                    .write_authority = if (writable) try recordDiagnostic(allocator, sites, site, DiagnosticSite.write_authority_step) else null,
                    .consume = switch (demand) {
                        .opaque_slot => .{ .slot = try recordDiagnostic(allocator, sites, site, DiagnosticSite.slot_required_step) },
                        .retire => .{ .storage = try recordDiagnostic(allocator, sites, site, DiagnosticSite.cleanup_retirement_step) },
                        else => .none,
                    },
                    .occupancy = if (requires_value) try recordDiagnostic(allocator, sites, site, DiagnosticSite.read_occupancy_step) else null,
                } },
            } } });
        }

        fn observationValidation(
            allocator: std.mem.Allocator,
            site: ?Site,
            mode: StorageAccess,
            sites: *Sites,
        ) !effect_instruction.Instruction.ObservationAccess.Validation {
            return .{
                .backing = try recordDiagnostic(allocator, sites, site, if (mode == .write) DiagnosticSite.write_backing_step else DiagnosticSite.read_backing_step),
                .temporal = try recordDiagnostic(allocator, sites, site, if (mode == .write) DiagnosticSite.write_generation_step else DiagnosticSite.read_generation_step),
            };
        }

        // A successful evaluation proves initialization. Bind its unknown
        // discriminant once so all consumers follow the same decision.
        fn appendDecision(allocator: std.mem.Allocator, arena: std.mem.Allocator, prefix: *std.ArrayList(effect_instruction.Instruction), target: Property, destination: usize, transitions: *std.ArrayList(Transition)) !void {
            for ([_]bool{ false, true }) |bit| {
                try prefix.append(allocator, booleanWrite(target, bit));
                defer _ = prefix.pop();
                try appendInstructions(allocator, arena, prefix.items, destination, transitions);
            }
        }

        // Keep elementary effects as instructions until they reach the
        // active graph. Only calls cross a published function interface.
        fn appendInstructions(
            allocator: std.mem.Allocator,
            arena: std.mem.Allocator,
            operations: []const effect_instruction.Instruction,
            destination: usize,
            transitions: *std.ArrayList(Transition),
        ) !void {
            try transitions.ensureUnusedCapacity(allocator, 1);
            const accesses = try arena.dupe(effect_instruction.Instruction, operations);
            for (accesses) |*instruction| {
                if (instruction.operation == .access_observation and instruction.operation.access_observation.use == .write) {
                    const write = &instruction.operation.access_observation.use.write;
                    write.operands = try arena.dupe(effect_instruction.Instruction, write.operands);
                }
            }
            transitions.appendAssumeCapacity(.{ .target = destination, .accesses = accesses });
        }

        const Witness = effect_instruction.Instruction.ObservationAccess.Witness;
        const StorageAccess = union(enum) { observe: ?*DomainUse, read, borrow_mut, write };

        // Resolve the observation together with the obligations needed to
        // reach it. Authority and occupancy belong to the subsequent effect:
        // a write may initialize an empty slot, and the RHS precedes the write.
        fn observeReference(
            allocator: std.mem.Allocator,
            graph: *const Graph.GlobalSemanticGraph,
            boundary: []const Port,
            snapshots: *const Snapshots,
            pointer: Site,
            site: Site,
            sites: *Sites,
            operations: *std.ArrayList(effect_instruction.Instruction),
        ) anyerror!ReferenceOperand {
            try accessValue(allocator, graph, boundary, snapshots, pointer, .read, sites, operations);
            const reference = try resolveReference(graph, allocator, boundary, snapshots, pointer, &.{});
            try requireLiveObservation(allocator, reference, site, sites, operations);
            return reference;
        }

        fn resolveReadReference(
            graph: *const Graph.GlobalSemanticGraph,
            allocator: std.mem.Allocator,
            boundary: []const Port,
            snapshots: *const Snapshots,
            pointer: Site,
            sites: *Sites,
            operations: *std.ArrayList(effect_instruction.Instruction),
        ) !ReferenceOperand {
            if (try borrowRoot(graph, pointer, .read_only, null) != pointer) return error.UnsupportedBody;
            try accessValue(allocator, graph, boundary, snapshots, pointer, .read, sites, operations);
            return resolveReferenceBase(graph, allocator, boundary, snapshots, pointer, sites, operations);
        }

        fn resolveReferenceBase(
            graph: *const Graph.GlobalSemanticGraph,
            allocator: std.mem.Allocator,
            boundary: []const Port,
            snapshots: *const Snapshots,
            base: Site,
            sites: *Sites,
            operations: *std.ArrayList(effect_instruction.Instruction),
        ) !ReferenceOperand {
            return resolveReferenceValue(graph, allocator, boundary, snapshots, base, &.{}, .{ .read = .{ .sites = sites, .operations = operations } });
        }

        // A whole-place footprint suffices for checking access. It cannot
        // identify the selected field for mutation or observation transport.
        fn borrowFootprint(graph: *const Graph.GlobalSemanticGraph, pointer: Site, permission: @import("../primitives/schema.zig").PointerMutability) !Site {
            return borrowRoot(graph, pointer, permission, null);
        }

        fn borrowRoot(graph: *const Graph.GlobalSemanticGraph, pointer: Site, permission: ?@import("../primitives/schema.zig").PointerMutability, capture: ?ProjectionBuffer) !Site {
            var base = pointer;
            while (graph.node(base).content == .address_of) {
                const storage = try StorageOperand.resolvePlace(graph, graph.node(base).content.address_of, capture);
                if (storage != .indirect) break;
                const ty = graph.node(base).ty orelse return error.UnsupportedBody;
                const shape = value_shape.describe(graph, ty);
                if (shape != .reference or (permission != null and shape.reference.mutability != permission.?)) return error.UnsupportedBody;
                base = storage.indirect;
            }
            return base;
        }

        fn requireLiveObservation(
            allocator: std.mem.Allocator,
            reference: ReferenceOperand,
            site: ?Site,
            sites: *Sites,
            operations: *std.ArrayList(effect_instruction.Instruction),
        ) !void {
            try operations.append(allocator, .{ .operation = .{ .access_observation = .{
                .source = reference,
                .use = .{ .observe = try observationValidation(allocator, site, .read, sites) },
            } } });
        }

        fn slotPayload(graph: *const Graph.GlobalSemanticGraph, inputs: []const Graph.Field, slot: u32) !Graph.GlobalTypeId {
            if (slot >= inputs.len) return error.InvalidInterface;
            const pointer = value_shape.describe(graph, inputs[slot].ty);
            if (pointer != .reference or pointer.reference.mutability != .read_write) return error.InvalidInterface;
            return pointer.reference.child;
        }

        const DomainOpening = struct {
            domain: *Population,
            destination: ValueWrite,
            requirement: ?usize = null,
        };

        const BoundMember = struct {
            domain: *Population,
            destination: ValueWrite,
            formal: []const OperandPort,
            base: usize,
        };

        // A direct primitive receives the observation already resolved for its
        // access check. Select its frame before touching the slot or payload.
        const DomainUse = struct {
            layout: *DomainLayout,
            payload: ?Graph.GlobalTypeId,
            insert: bool,
            empty: bool,
            selected: ?*Population = null,

            fn bind(self: *DomainUse, reference: ReferenceOperand, site: Site) !*const Witness {
                if (self.selected != null) return error.InvalidInterface;
                const key = if (reference.projection == null and reference.through == null) reference.selection() else null;
                const row = try self.layout.get(site, key, self.payload, self.insert);
                if (!self.empty and !self.insert) _ = try self.layout.demand(row, site, 0);
                self.selected = row;
                return row.witness(self.layout.ev, site, .domain, self.empty);
            }
        };

        // Only a storage coordinate is a stable selector. An observation
        // slot holds a value which can change. Never split the linear state
        // just because two such slots have different names.
        const DomainLayout = struct {
            ev: *Evaluation,
            ports: *std.ArrayList(Property),
            next: *usize,
            paths: std.mem.Allocator,
            rows: std.ArrayList(*Population) = .empty,

            fn create(self: *DomainLayout, key: ?Property) !*Population {
                const ports = self.ports;
                const next = self.next;
                const allocator = self.ev.allocator;
                const arena = self.ev.snapshots.arena;
                const start = ports.items.len;
                const domain = std.math.cast(u30, next.*) orelse return error.GraphTooLarge;
                const endpoint = std.math.cast(u30, next.* + 1) orelse return error.GraphTooLarge;
                const bound = std.math.cast(u30, next.* + 2) orelse return error.GraphTooLarge;
                next.* += 3;
                for ([_]u32{ domain, endpoint, bound }) |region|
                    try ports.appendSlice(allocator, referencePorts(region)[0..2]);
                try ports.append(allocator, .{ .region = domain, .kind = .remainder });
                const active: u32 = @intCast(ports.items.len);
                try ports.append(allocator, .{ .region = domain, .kind = .local_control });

                const row = try arena.create(Population);
                const open = if (key) |selector| !Property.isFramePlace(selector.region) else for (self.ev.boundary) |port| {
                    if (!port.property.kind.isControl()) break true;
                } else false;
                row.* = .{
                    .start = @intCast(start),
                    .domain = domain,
                    .endpoint = endpoint,
                    .bound = bound,
                    .active = active,
                    .selector = key,
                    .open = open,
                };
                try self.rows.append(arena, row);
                return row;
            }

            fn get(self: *DomainLayout, site: Site, selector: ?Property, payload: ?Graph.GlobalTypeId, stage: bool) !*Population {
                const key = if (selector) |p| switch (p.kind) {
                    .generation, .value_generation => selector,
                    else => null,
                } else null;
                defer self.ev.ports = self.ports.items;
                const row = for (self.rows.items) |candidate| {
                    if (std.meta.eql(candidate.selector, key)) break candidate;
                    if (candidate.selector == null or key == null) return error.UnsupportedOpaquePayload;
                } else try self.create(key);
                if (payload) |ty| {
                    if (row.payload) |existing| {
                        if (!@import("../global/types.zig").equal(self.ev.graph, existing, ty)) return error.UnsupportedOpaquePayload;
                    }
                    row.payload = ty;
                    if (stage and row.staging == null) row.staging = try self.member(site, ty, .detached, self.ev.snapshots.arena);
                }
                return row;
            }

            // Calls can read several members at once. Reuse private carriers
            // across edges, but never let co-bound formals consume the same
            // carrier. Only an open domain can need caller-supplied tuples.
            fn demand(self: *DomainLayout, row: *Population, site: Site, ordinal: usize) !ValueWrite {
                const ty = row.payload orelse return error.UnsupportedOpaquePayload;
                const arena = self.ev.snapshots.arena;
                defer self.ev.ports = self.ports.items;
                if (row.open) {
                    const arg = try self.member(site, ty, .input, if (row.incoming.len == 0) self.paths else arena);
                    if (row.incoming.len == 0) row.incoming = arg.layout.?;
                    try row.parameters.append(arena, Population.bundle(arg));
                }
                if (ordinal == row.selected.items.len)
                    try row.selected.append(arena, try self.member(site, ty, .detached, arena));
                return row.selected.items[ordinal];
            }

            fn member(self: *DomainLayout, site: Site, ty: Graph.GlobalTypeId, side: ReferenceBoundary, arena: std.mem.Allocator) !ValueWrite {
                const graph = self.ev.graph;
                const allocator = self.ev.allocator;
                const ports = self.ports;
                const next = self.next;
                var layout: std.ArrayList(OperandPort) = .empty;
                defer layout.deinit(allocator);
                const start = ports.items.len;
                // Every member consumes a position. Only a value with
                // destruction obligations carries custody alongside it.
                const kind = writableFact(graph, ty);
                if (kind != .owner) {
                    const occupied: Property = .{ .region = std.math.cast(u30, next.*) orelse return error.GraphTooLarge, .kind = .value_occupied };
                    next.* += 1;
                    try ports.append(allocator, occupied);
                    try layout.append(allocator, .{ .binding = site, .property = occupied });
                }
                try appendValuePorts(graph, allocator, arena, site, ty, next, ports, &layout, side);
                for (layout.items) |leaf| switch (leaf.property.kind) {
                    .acquisition_receipt, .execution_receipt, .variant_tag => return error.UnsupportedOpaquePayload,
                    else => {},
                };
                return .{ .target = @intCast(start), .kind = kind, .operand = site, .layout = try arena.dupe(OperandPort, layout.items) };
            }

            fn ranges(self: *const DomainLayout) ![]const EffectSummary.LifetimeRange {
                const result = try self.ev.snapshots.arena.alloc(EffectSummary.LifetimeRange, self.rows.items.len);
                for (self.rows.items, result) |row, *range|
                    range.* = .{ .selector = row.selector, .first = row.start, .active = row.active, .open = row.open };
                return result;
            }

            fn frame(self: *DomainLayout, entry: *Instructions, post: *Instructions) ![]OpenDomain {
                var published: std.ArrayList(OpenDomain) = .empty;
                for (self.rows.items) |row| {
                    try row.frame(self.ev, entry, post);
                    if (row.open) try published.append(self.paths, .{
                        .selector = row.selector,
                        .payload = row.payload,
                        .incoming = row.incoming,
                        .count = row.parameters.items.len,
                    });
                }
                return published.items;
            }

            fn bindCall(self: *DomainLayout, allocator: std.mem.Allocator, site: Site, callee: *const FunctionEffects, arguments: []u32, origins: *std.ArrayList(?layout_ports.Selection)) ![]const BoundMember {
                if (callee.open_domains.len == 0) return &.{};
                var members: std.ArrayList(BoundMember) = .empty;
                if (origins.items.len != 0) try origins.appendNTimes(allocator, null, arguments.len - callee.inputs.len);
                var start = callee.inputs.len;
                for (callee.open_domains) |role| {
                    const actual = if (role.selector) |key| find: {
                        for (callee.inputs, 0..) |port, i| {
                            if (!std.meta.eql(port.property, key)) continue;
                            if (origins.items.len != 0 and origins.items[i] != null) break :find null;
                            if (arguments[i] >= self.ports.items.len) return error.UnsupportedOpaquePayload;
                            break :find self.ports.items[arguments[i]];
                        }
                        return error.InvalidInterface;
                    } else null;
                    const row = try self.get(site, actual, role.payload, false);
                    for (arguments[start..][0..OpenDomain.header], row.start..) |*slot, i| slot.* = @intCast(i);
                    start += OpenDomain.header;
                    var ordinal: usize = 0;
                    for (members.items) |bound| if (bound.domain == row) {
                        ordinal += 1;
                    };
                    for (0..role.count) |_| {
                        const formal = role.incoming;
                        const taken = try self.demand(row, site, ordinal);
                        try Population.bindMember(allocator, self.ports.items, formal, taken, start, arguments, origins);
                        try members.append(self.ev.snapshots.arena, .{ .domain = row, .destination = taken, .formal = formal, .base = start });
                        start += formal.len;
                        ordinal += 1;
                    }
                }
                return members.items;
            }

            fn openings(self: *DomainLayout, bindings: []const BoundMember, effect: *const EffectSummary) ![]const DomainOpening {
                var result: std.ArrayList(DomainOpening) = .empty;
                for (bindings) |binding| {
                    const index = try OpenDomain.opening(binding.formal, self.ev.allocator, effect, binding.base) orelse continue;
                    try result.append(self.ev.snapshots.arena, .{ .domain = binding.domain, .destination = binding.destination, .requirement = index });
                }
                return result.items;
            }

            fn connect(self: *DomainLayout, edge: *EffectSummary.FlowEdge, changes: []const DomainOpening, site: ?Site) !void {
                if (changes.len == 0) return;
                const ev = self.ev;
                const slots = try ev.snapshots.arena.alloc(EffectSummary.Opening, changes.len);
                var suffix: Instructions = .empty;
                defer suffix.deinit(ev.allocator);
                for (changes, slots) |change, *slot| {
                    const row = change.domain;
                    const taken = change.destination;
                    const location = site orelse taken.operand;
                    slot.* = .{
                        .root = row.root(),
                        .destination = Population.bundle(taken),
                        .parameters = row.parameters.items,
                        .missing = try recordDiagnostic(ev.allocator, ev.sites, location, DiagnosticSite.member_required_step),
                        .validation = try observationValidation(ev.allocator, location, .read, ev.sites),
                        .requirement = change.requirement,
                    };
                    // Only the result and earlier checks retain dependencies
                    // once the operation consumes this private carrier.
                    try Population.requireConsumed(taken, ev, site, &suffix);
                    try Population.clearObservations(ev.allocator, ev.ports[taken.target..][0..taken.layout.?.len], &suffix);
                }
                try edge.bindOpenings(slots);
                const after = if (edge.call_transition) |*call| &call.continuation else &edge.accesses;
                after.* = try std.mem.concat(ev.snapshots.arena, effect_instruction.Instruction, &.{ after.*, suffix.items });
            }
        };

        const Population = struct {
            start: u32,
            selector: ?Property,
            payload: ?Graph.GlobalTypeId = null,
            open: bool,
            incoming: []const OperandPort = &.{},
            parameters: std.ArrayList(effect_instruction.Instruction.Bundle) = .empty,
            domain: u32,
            endpoint: u32,
            bound: u32,
            active: u32,
            selected: std.ArrayList(ValueWrite) = .empty,
            staging: ?ValueWrite = null,

            fn root(self: Population) u32 {
                return self.start + OpenDomain.witnesses;
            }

            fn bundle(value: ValueWrite) effect_instruction.Instruction.Bundle {
                return .{ .start = value.target, .width = @intCast(value.layout.?.len) };
            }

            fn occupied(value: ValueWrite) Property {
                return value.output(&.{}, &.{}, .value_occupied).?;
            }

            // Observations of a detached value are meaningful only while
            // occupied. Keep the token and occupancy checks independent.
            fn clearObservations(allocator: std.mem.Allocator, ports: []const Property, ops: *Instructions) !void {
                for (ports) |property| switch (property.kind) {
                    .reference_origin, .generation_snapshot, .backing_valid => try ops.append(allocator, .{
                        .operation = .{ .property = .{ .target = property, .action = .clear_observation } },
                    }),
                    else => {},
                };
            }

            fn witness(self: Population, ev: *const Evaluation, site: Site, part: enum { domain, endpoint }, bind: bool) !*const Witness {
                const proof = try ev.snapshots.arena.create(Witness);
                proof.* = .{
                    .target = if (part == .endpoint) self.endpoint else self.domain,
                    .bound = if (part == .endpoint) self.bound else null,
                    .bind_vacant = bind,
                    .diagnostic = try recordDiagnostic(ev.allocator, ev.sites, site, DiagnosticSite.member_domain_step),
                };
                return proof;
            }

            fn retained(self: Population) Property {
                return .{ .region = self.domain, .kind = .local_control };
            }

            fn requireClosed(self: Population, ev: *const Evaluation, site: ?Site, ops: *Instructions) !void {
                try appendAccessCheck(ev.allocator, ev.sites, ops, site, DiagnosticSite.member_retained_step, .{
                    .target = self.retained(),
                    .action = .{ .require = false },
                });
            }

            fn frame(self: Population, ev: *const Evaluation, entry: *Instructions, post: *Instructions) !void {
                if (!self.open) {
                    try entry.append(ev.allocator, .{ .operation = .{ .population = .{ .root = self.root(), .action = .begin } } });
                    try clearObservations(ev.allocator, ev.ports[self.start..self.active], entry);
                    try entry.append(ev.allocator, booleanWrite(self.retained(), false));
                    try self.requireClosed(ev, null, post);
                }
                for (self.selected.items) |slot| try initializeScratch(ev, entry, slot);
                if (self.staging) |slot| try initializeScratch(ev, entry, slot);
            }

            fn initializeScratch(ev: *const Evaluation, entry: *Instructions, value: ValueWrite) !void {
                const scratch = ev.ports[value.target..][0..value.layout.?.len];
                try clearObservations(ev.allocator, scratch, entry);
                for (scratch) |property| switch (property.kind) {
                    .value_occupied, .value_custody => try entry.append(ev.allocator, vacantValue(property).?),
                    .value_generation => try entry.append(ev.allocator, .{ .operation = .{ .property = .{ .target = property, .action = .fresh } } }),
                    else => {},
                };
            }

            fn requireConsumed(taken: ValueWrite, ev: *const Evaluation, site: ?Site, ops: *Instructions) !void {
                try appendAccessCheck(ev.allocator, ev.sites, ops, site, DiagnosticSite.member_balance_step, .{
                    .target = occupied(taken),
                    .action = .{ .require = false },
                });
            }

            fn exhaust(self: Population, ev: *const Evaluation, site: Site, ops: *Instructions) !void {
                try ops.append(ev.allocator, .{
                    .operation = .{ .population = .{ .root = self.root(), .action = .require_empty } },
                    .diagnostic = try recordDiagnostic(ev.allocator, ev.sites, site, DiagnosticSite.member_occupied_step),
                });
                try clearObservations(ev.allocator, referencePorts(self.endpoint)[0..2], ops);
                try clearObservations(ev.allocator, referencePorts(self.bound)[0..2], ops);
                try ops.append(ev.allocator, booleanWrite(self.retained(), false));
            }

            fn transfer(self: Population, ev: *const Evaluation, site: Site, source: ?Site, write: ?ValueWrite, ops: *Instructions) !void {
                if (source) |operand| {
                    const added = self.staging orelse return error.UnsupportedOpaquePayload;
                    try ops.append(ev.allocator, booleanWrite(self.retained(), true));
                    try appendAccessCheck(ev.allocator, ev.sites, ops, site, DiagnosticSite.member_balance_step, .{
                        .target = occupied(added),
                        .action = .{ .require = false },
                    });
                    if (added.kind == .owner and ev.snapshots.evaluated(operand) == null) return error.UnsupportedOpaquePayload;
                    try ev.assemble(view(added), operand, ops, ops);
                    try ops.append(ev.allocator, booleanWrite(occupied(added), true));
                    try ops.append(ev.allocator, .{
                        .operation = .{ .population = .{ .root = self.root(), .action = .{ .insert = bundle(added) } } },
                        .diagnostic = try recordDiagnostic(ev.allocator, ev.sites, site, DiagnosticSite.member_balance_step),
                    });
                    return;
                }
                const taken = self.selected.items[0];
                const destination = write orelse return error.UnsupportedOpaquePayload;
                try appendAccessCheck(ev.allocator, ev.sites, ops, site, DiagnosticSite.member_required_step, booleanCheck(occupied(taken).region, .value_occupied));
                try destination.moveFrom(ev.allocator, ev.snapshots.aggregate_ports, view(taken), .value, site, ev.sites, ops);
            }

            fn view(value: ValueWrite) OperandPort.View {
                return OperandPort.view(value.layout.?, value.operand, &.{});
            }

            // Map the same ordinary ports whether the caller is closing
            // the population here or passing the open cut on to its caller.
            fn bindMember(allocator: std.mem.Allocator, ports: []const Property, incoming: []const OperandPort, taken: ValueWrite, base: usize, arguments: []u32, origins: *std.ArrayList(?layout_ports.Selection)) !void {
                const source = view(taken);
                for (incoming, arguments[base..][0..incoming.len], 0..) |formal, *slot, i| {
                    const path = formal.projections;
                    const kind = formal.property.kind;
                    if (source.get(path, .reference_origin)) |origin| {
                        if (!kind.isValueProperty()) {
                            slot.* = try bindObservation(allocator, ports, incoming, base, arguments.len, i, .stored(origin.property.region), origins);
                            continue;
                        }
                    }
                    slot.* = try propertyCoordinate(ports, (source.get(path, kind) orelse return error.UnsupportedProjection).property);
                }
            }
        };

        // A transfer has one payload type, regardless of how its endpoints
        // were evaluated. Publish a result only after both endpoints succeed.
        fn opaquePayload(graph: *const Graph.GlobalSemanticGraph, function: Graph.Function, movement: @import("../primitives/registry.zig").OpaqueTransfer) !Graph.GlobalTypeId {
            const inputs = graph.fields.items[function.input.start..][0..function.input.len];
            const payload = switch (movement.source) {
                .slot => |slot| try slotPayload(graph, inputs, slot),
                .value => |value| if (value < inputs.len) inputs[value].ty else return error.InvalidInterface,
            };
            const target = switch (movement.destination) {
                .slot => |slot| try slotPayload(graph, inputs, slot),
                .result => if (function.output.len == 1) graph.fields.items[function.output.start].ty else return error.InvalidInterface,
            };
            if (!@import("../global/types.zig").equal(graph, payload, target)) return error.InvalidInterface;
            return payload;
        }

        fn plainResult(graph: *const Graph.GlobalSemanticGraph, payload: Graph.GlobalTypeId, movement: @import("../primitives/registry.zig").OpaqueTransfer, write: ?ValueWrite, ports: []const Property) !?ValueWrite {
            const fact = valueFact(graph, payload) orelse return error.UnsupportedOpaquePayload;
            if (movement.destination != .result) return null;
            const update = write orelse return error.UnsupportedBody;
            if (update.kind != fact or update.field != null or ports[update.target].kind != .local_control)
                return error.UnsupportedBody;
            return update;
        }

        fn primitiveArgument(graph: *const Graph.GlobalSemanticGraph, formals: []const Graph.Field, arguments: []const Graph.ValueField, ordinal: u32) !Site {
            if (ordinal >= formals.len) return error.UnsupportedBody;
            return namedArgument(graph, arguments, formals[ordinal].name);
        }

        const ResolvedCall = struct {
            callee: ?Graph.GlobalFunctionId,
            input: Site,
            parameters: Graph.FieldRange,
            capture: ?struct {
                call: Graph.VirtualCall,
                reference: ReferenceOperand,
                contract: MethodContract,
                rule: ?ResultRule,
            } = null,
        };

        // Dispatch reads a handle even for an empty access bound. The
        // receiver is the observation stored there, not the address used
        // by the expression that originally created the descriptor.
        fn readHandle(allocator: std.mem.Allocator, graph: *const Graph.GlobalSemanticGraph, boundary: []const Port, snapshots: *const Snapshots, slot: Site, receiver: ReferenceOperand, site: Site, sites: *Sites, reads: *std.ArrayList(effect_instruction.Instruction)) !void {
            const handle = graph.node(slot).content;
            if (handle == .address_of)
                try accessValue(allocator, graph, boundary, snapshots, handle.address_of, .read, sites, reads)
            else
                try requireStorageAccess(allocator, graph, boundary, snapshots, slot, site, .read, sites, reads);
            try requireLiveObservation(allocator, receiver, site, sites, reads);
        }

        // A closed bound applies before any implementation effects. The
        // selected receiver is independent of the slot holding the handle.
        fn requireDeclaredAccess(allocator: std.mem.Allocator, graph: *const Graph.GlobalSemanticGraph, boundary: []const Port, snapshots: *const Snapshots, dispatch: Graph.VirtualCall, contract: MethodContract, arguments: []const Graph.ValueField, receiver: ReferenceOperand, call_site: Site, sites: *Sites, reads: *std.ArrayList(effect_instruction.Instruction)) !void {
            for (contract.access_bounds) |bound| {
                if (bound.input_index >= arguments.len) return error.InvalidInterface;
                const actual = arguments[bound.input_index].value;
                if (reservedSource(graph, graph.node(actual).ty orelse return error.UnsupportedVirtual, bound)) {
                    // The loan already authorized and froze the source.
                    // Require the transferred witness, never fresh access
                    // to the packet through its now suspended sender.
                    const source = ValueSource{ .site = actual, .path = &.{} };
                    const receipt = try source.property(allocator, graph, boundary, snapshots, .execution_receipt);
                    try appendAccessCheck(allocator, sites, reads, call_site, DiagnosticSite.execution_required_step, .{
                        .target = receipt,
                        .action = .{ .require_available = true },
                    });
                    continue;
                }
                if (bound.projections.len != 0 or bound.fields.len != 0) return error.UnsupportedVirtual;
                if (bound.domain_index != null and bound.input_index != dispatch.self_input_index) return error.UnsupportedVirtual;
                if (bound.input_index == dispatch.self_input_index) {
                    try requireObservationAccess(allocator, receiver, call_site, .{ .value = bound.write }, sites, reads);
                } else {
                    try requireStorageAccess(allocator, graph, boundary, snapshots, arguments[bound.input_index].value, call_site, if (bound.write) .write else .read, sites, reads);
                }
            }
        }

        // A method without outcomes may forward one value or expose
        // only its accesses and the initialization of a plain result.
        fn accessAndResult(contract: MethodContract) bool {
            return contract.output_count <= 1 and contract.outcomes.len == 0 and
                contract.completed_executions.len == 0 and contract.execution_transfers.len == 0 and
                contract.invalidates.len == 0 and contract.relocations.len == 0 and contract.owned_outputs.len == 0 and
                contract.transfers.len + contract.referents.len <= contract.output_count and
                contract.dependencies.len == contract.referents.len and
                (contract.referents.len == 0 or std.meta.eql(contract.referents[0], contract.dependencies[0]));
        }

        // A closed result is determined by the public method signature.
        // No implementation identity is needed in its caller. A forwarded
        // value has an exact source. A new value needs a construction
        // proof for every outcome, including the absence of other rights.
        const ResultRule = union(enum) {
            forward: u32,
            construct: value_shape.Construction,

            fn forCall(graph: *const Graph.GlobalSemanticGraph, call: Graph.VirtualCall) !?ResultRule {
                const contract = graph.virtual_registries.items[@intFromEnum(call.safety_methods)].safety_contract orelse return error.UnsupportedVirtual;
                const outputs = @import("../global/types.zig").fields(graph, call.output_type) orelse return error.UnsupportedVirtual;
                return resolve(graph, contract, outputs);
            }

            fn resolve(graph: *const Graph.GlobalSemanticGraph, contract: MethodContract, outputs: Graph.FieldRange) ?ResultRule {
                if (outputs.len != 1 or contract.output_count != 1) return null;
                if (accessAndResult(contract)) {
                    if (contract.transfers.len == 1) return .{ .forward = contract.transfers[0].input_index };
                    if (contract.referents.len == 1) return .{ .forward = contract.referents[0].input_index };
                    return null;
                }
                // A fresh result with no captures can close the interface
                // only when the method has an explicit access bound.
                if (!contract.bounded_access or contract.general_conditions or contract.isolated or
                    contract.transfers.len != 0 or contract.referents.len != 0 or contract.invalidates.len != 0 or
                    contract.relocations.len != 0 or contract.execution_transfers.len != 0 or contract.completed_executions.len != 0)
                    return null;
                const shape = value_shape.Construction.describeResult(graph, graph.fields.items[outputs.start].ty) orelse return null;
                if (shape.alternatives == 0) return null;
                for (contract.outcomes) |outcome| {
                    if (outcome.output_index != 0 or outcome.input_index != null or outcome.variant_index == null or
                        outcome.variant_index.? >= shape.alternatives or outcome.execution_transfers.len != 0 or outcome.completed_executions.len != 0)
                        return null;
                }
                return .{ .construct = shape };
            }
        };

        // A transfer is a relation between full values, independent of
        // access to the observations they carry. A hidden implementation
        // must prove the same relation as a statically selected one.
        fn checkErasedInterface(self: *Publisher, call: Graph.VirtualCall, inputs: Graph.FieldRange, contract: MethodContract, rule: ?ResultRule) !void {
            const graph = self.graph;
            const types = @import("../global/types.zig");
            const outputs = types.fields(graph, call.output_type) orelse return error.UnsupportedVirtual;
            if (outputs.len != contract.output_count or (!accessAndResult(contract) and rule == null))
                return error.UnsupportedVirtual;
            if (contract.referents.len != 0) {
                const ref = contract.referents[0];
                if (ref.input_index == call.self_input_index or ref.input_index >= inputs.len or ref.output_index != 0)
                    return error.UnsupportedVirtual;
            }
            var transferred: ?usize = null;
            if (outputs.len == 1) {
                const result = graph.fields.items[outputs.start].ty;
                if (contract.transfers.len == 1) {
                    const transfer = contract.transfers[0];
                    if (transfer.output_index != 0 or transfer.input_index >= inputs.len) return error.InvalidInterface;
                    const source = graph.fields.items[inputs.start + transfer.input_index].ty;
                    if (!value_shape.transport(graph, result).movesOwner() or !types.equal(graph, source, result)) return error.UnsupportedVirtual;
                    transferred = transfer.input_index;
                } else if (rule == null and valueFact(graph, result) != .initialization) return error.UnsupportedVirtual;
            }
            for (graph.fields.items[inputs.start..][0..inputs.len], 0..) |field, ordinal| {
                const shape = value_shape.describe(graph, field.ty);
                if (ordinal == call.self_input_index) {
                    if (shape != .reference or shape.reference.mutability != call.self_permission) return error.UnsupportedVirtual;
                } else if (ordinal != transferred and shape != .reference and valueFact(graph, field.ty) != .initialization and valueFact(graph, field.ty) != .boolean) {
                    if (outputs.len != 0 or !value_shape.Value.fromType(graph, field.ty).carries_address) return error.UnsupportedVirtual;
                }
            }
        }

        const MethodContract = @import("../primitives/schema.zig").MethodSafetyContract;
        const AccessBound = MethodContract.AccessBound;

        const Domain = @import("../primitives/schema.zig").StorageDomainMapping;
        const ContractRegions = layout_ports.ContractRegions;

        // A sealed owner exposes one reserved source for the synchronous
        // copy. Check the contract against its type, including the final
        // dereference. A sibling field or a second referent is not evidence.
        fn reservedSource(graph: *const Graph.GlobalSemanticGraph, ty: Graph.GlobalTypeId, bound: AccessBound) bool {
            if (bound.write or bound.domain_index != null or bound.projections.len != 2 or
                bound.projections[0] != .field or bound.projections[1] != .dereference or
                @import("../global/types.zig").receiptKind(graph, ty) != .execution) return false;
            const fields = value_shape.describe(graph, ty).literalFields() orelse return false;
            const selected = bound.projections[0].field;
            if (selected >= fields.len) return false;
            for (graph.fields.items[fields.start..][0..fields.len], 0..) |field, index| {
                if (index == selected) {
                    if (value_shape.describe(graph, field.ty) != .reference) return false;
                } else if (value_shape.containsObservation(graph, field.ty)) return false;
            }
            return true;
        }

        fn verifyAccess(self: *Publisher, publication: *const FunctionEffects, signature: Graph.Function, contract: MethodContract, regions: ContractRegions, erased: bool) !std.DynamicBitSetUnmanaged {
            const graph = self.graph;
            const bindings = graph.binding_refs.items[signature.input_bindings.start..][0..signature.input_bindings.len];
            var readable = try std.DynamicBitSetUnmanaged.initEmpty(self.allocator, publication.inputs.len);
            defer readable.deinit(self.allocator);
            var writable = try std.DynamicBitSetUnmanaged.initEmpty(self.allocator, publication.inputs.len);
            errdefer writable.deinit(self.allocator);
            var transferred = try std.DynamicBitSetUnmanaged.initEmpty(self.allocator, publication.inputs.len);
            defer transferred.deinit(self.allocator);
            for (publication.inputs, 0..) |port, ordinal| {
                const ty = graph.binding(port.binding).ty;
                const shape = value_shape.describe(graph, ty);
                if (shape != .reference) {
                    // Local consumption gives no rights over the referent.
                    // Only unconditional leaves can require a live token.
                    if (port.property.kind == .value_occupied or
                        (port.property.kind == .value_custody and !conditionalMember(port.projections)) or
                        port.property.kind == .execution_receipt and @import("../global/types.zig").receiptKind(graph, ty) == .execution)
                        transferred.set(ordinal);
                } else if (erased and port.projections.len != 0) {
                    // A receiver bound never grants access to a reference
                    // stored in that receiver. Its role must be explicit.
                    return error.UnsupportedVirtualRequirements;
                }
                if (!contract.bounded_access and shape == .reference) {
                    readable.set(ordinal);
                    if (shape.reference.mutability == .read_write) writable.set(ordinal);
                }
            }
            var steps: std.ArrayList(Projection) = .empty;
            defer steps.deinit(self.allocator);
            for (contract.access_bounds) |bound| {
                if (bound.input_index >= bindings.len) return error.InvalidInterface;
                const binding = bindings[bound.input_index];
                const ty = graph.binding(binding).ty;
                if (reservedSource(graph, ty, bound)) {
                    for (publication.inputs, 0..) |port, ordinal| {
                        if (port.binding == binding and port.property.kind == .execution_receipt) readable.set(ordinal);
                    }
                    continue;
                }
                if (bound.fields.len != 0 or (bound.domain_index != null and bound.projections.len != 0)) return error.UnsupportedVirtual;
                for (try regions.paths(bound.domain_index)) |path| {
                    const target = try regions.referenceTarget(self.allocator, bound.input_index, binding, path, bound.projections, bound.write, &steps);
                    var checked = false;
                    for (publication.inputs, 0..) |port, ordinal| {
                        if (port.binding != binding) continue;
                        // Locating a mapped region reads the receiver. It
                        // grants no right to follow a sibling reference.
                        if (bound.domain_index != null and port.projections.len == 0) readable.set(ordinal);
                        if (!target.matches(port)) continue;
                        readable.set(ordinal);
                        if (bound.write) writable.set(ordinal);
                        if (target == .capture and port.property.kind == .generation) {
                            // The erased caller executes the public graph. Its
                            // bound applies on refusal and divergence as well.
                            for (publication.effects.effects.items) |*effect| {
                                if (!effect.checksEntryAccess(port.property.region, bound.write))
                                    return error.ContractRegionNotChecked;
                            }
                            checked = true;
                        }
                    }
                    if (target == .capture and !checked) return error.ContractRegionNotChecked;
                }
            }
            for (publication.effects.effects.items) |*effect| {
                if (!effect.requiresOnlyAccess(.{ .readable = &readable, .writable = &writable, .linear = &transferred, .retains_checks = !erased }))
                    return if (contract.bounded_access) error.ContractAccessNotProven else error.UnsupportedVirtualRequirements;
            }
            return writable;
        }

        fn disposesExecution(clauses: anytype, ordinal: u32) bool {
            for (clauses.execution_transfers) |transfer| if (transfer.input_index == ordinal) return true;
            return std.mem.indexOfScalar(u32, clauses.completed_executions, ordinal) != null;
        }

        // A by-value carrier leaves the input frame on every return.
        // Each outcome still needs its own positive proof of disposition.
        fn dischargesInput(graph: *const Graph.GlobalSemanticGraph, publication: *const FunctionEffects, contract: MethodContract, ordinal: u32) bool {
            for (contract.transfers) |transfer| if (transfer.input_index == ordinal) return true;
            if (disposesExecution(contract, ordinal)) return true;
            results: for (publication.results, 0..) |result, index| {
                const variants = variantCount(graph, graph.binding(result).ty);
                if (variants == 0) continue;
                for (0..variants) |variant| {
                    for (contract.outcomes) |outcome| {
                        if (outcome.output_index == index and outcome.variant_index == @as(u32, @intCast(variant)) and disposesExecution(outcome, ordinal)) break;
                    } else continue :results;
                }
                return true;
            }
            return false;
        }

        // A consuming edge retires owned subobjects and their private
        // backing. A reference field does not confer ownership of its target.
        fn retiredWithOwner(graph: *const Graph.GlobalSemanticGraph, port: Port) !bool {
            if (port.stored_observation) return true;
            return switch (port.property.kind) {
                .value_custody, .value_generation, .execution_receipt => true,
                else => try isAddressPort(graph, port),
            };
        }

        pub fn verifySelected(self: *Publisher, publication: *const FunctionEffects, proof: Graph.ContractSafetyConformance) !void {
            const signature = self.graph.function(proof.method);
            if (proof.contract.relocations.len != 0 and proof.effect_model == null) {
                return self.verifyMoves(publication, signature, proof.contract, signature.input_bindings, null);
            }
            // The selected lifecycle wrapper consumes self at the cleanup
            // edge, after its body. A reused ordinary body has no such edge.
            const lifecycle = signature.flags.is_deinit and
                self.graph.contract_conformances.items[proof.selection.conformance].declaration ==
                    @import("../global/standard_contracts.zig").standardDefinition(self.graph, "Deinit");
            const regions = ContractRegions{ .graph = self.graph, .mappings = proof.domains, .captures = proof.captures };
            if (proof.effect_model) |model| {
                // Static selection can precede completion of the model's types.
                const receiver = proof.receiver_input_index orelse return error.InvalidInterface;
                if (!@import("../global/types.zig").modelMatches(self.graph, model, signature.input, signature.output, receiver))
                    return error.ContractModelSignature;
                try self.verifySpecification(publication, signature, proof.contract, regions, receiver, model);
            }
            try self.verifyMethod(publication, signature, proof.contract, regions, if (lifecycle) .cleanup else .retained);
        }

        // A selected implementation and its erased descriptor make the
        // same promise. Only erased callers execute the public relation.
        fn verifySpecification(self: *Publisher, publication: *const FunctionEffects, actual: Graph.Function, contract: MethodContract, regions: ContractRegions, receiver: u32, id: Graph.GlobalFunctionId) !void {
            if (receiver >= actual.input.len) return error.InvalidInterface;
            const model = self.graph.function(id);
            const spec = try self.inferFlow(id);
            var roles = regions;
            roles.model = .{ .input = receiver, .provider = self.graph.fields.items[actual.input.start + receiver].ty };
            try self.verifyMethod(spec, model, contract, roles, .retained);
            try self.verifyModel(publication, actual.input_bindings, spec, model.input_bindings, receiver, contract.access_bounds, regions.captures);
        }

        fn verifyMoves(self: *Publisher, publication: *const FunctionEffects, signature: Graph.Function, contract: MethodContract, formals: Graph.BindingRange, erased_receiver: ?u32) !void {
            var spec = try self.declaredStorageFlow(contract, formals, erased_receiver);
            defer spec.deinit(self.allocator);
            self.verifyModel(publication, signature.input_bindings, &spec, formals, erased_receiver, &.{}, &.{}) catch |err| switch (err) {
                error.ContractModelNotProven, error.UnsupportedVirtualRole => return error.ContractRelocationNotProven,
                else => return err,
            };
        }

        // A named mapping freezes the path, independently of whether
        // the method borrows the target or returns an observation of it.
        const MappedField = struct {
            binding: Graph.GlobalBindingId,
            fields: []const u32,

            fn resolve(graph: *const Graph.GlobalSemanticGraph, descriptor: Graph.Virtualize, path: Domain.Path) !?MappedField {
                if (path.nested_domain != null) return error.UnsupportedProjection;
                if (path.fields.len == 0) return null;
                const operand = graph.node(descriptor.value).content;
                if (operand != .address_of) return error.UnsupportedProjection;
                return .{ .binding = try forwardedBinding(graph, operand.address_of), .fields = path.fields };
            }

            fn property(field: MappedField, slots: []const Port, kind: Property.Kind) ?Property {
                for (slots) |slot| {
                    if (slot.property.kind != kind or slot.binding != field.binding or slot.projections.len != field.fields.len) continue;
                    for (slot.projections, field.fields) |step, index| {
                        if (step != .field or step.field != index) break;
                    } else return slot.property;
                }
                return null;
            }
        };

        fn captureRegions(
            allocator: std.mem.Allocator,
            graph: *const Graph.GlobalSemanticGraph,
            descriptor: Graph.Virtualize,
            values: []const Port,
            anchors: []const Port,
            handle: u32,
            site: Site,
            sites: *Sites,
            operations: *Instructions,
        ) !void {
            var snapshots: std.ArrayList(Property) = .empty;
            defer snapshots.deinit(allocator);
            for (descriptor.domains) |domain| {
                // A domain may give several names to one generation. Check
                // the observed values only against *other* domains.
                const previous = snapshots.items.len;
                for (domain.paths) |path| {
                    const field = try MappedField.resolve(graph, descriptor, path) orelse continue;
                    if (descriptor.domains.len > 1) {
                        const saved = field.property(values, .generation_snapshot) orelse return error.UnsupportedProjection;
                        for (snapshots.items[0..previous]) |peer| {
                            try appendAccessCheck(allocator, sites, operations, site, DiagnosticSite.domain_separation_step, .{
                                .target = saved,
                                .other = peer,
                                .action = .{ .require_identity = false },
                            });
                        }
                        try snapshots.append(allocator, saved);
                    }
                    // The handle keeps the receiver's identity and grant.
                    // Each mapped slot contributes just its observed version.
                    const anchor = field.property(anchors, .generation) orelse return error.InvalidInterface;
                    try operations.append(allocator, .{
                        .operation = .{ .observe = .{
                            .source = .stored(handle),
                            .destination = handle,
                            .mode = .{ .restrict = .current(anchor.region) },
                        } },
                        .diagnostic = try recordDiagnostic(allocator, sites, site, DiagnosticSite.read_backing_step),
                    });
                }
            }
        }

        fn verifyVirtualDescriptor(self: *Publisher, descriptor: Graph.Virtualize) !void {
            const graph = self.graph;
            const methods = graph.virtual_registry_refs.items[descriptor.safety_methods.start..][0..descriptor.safety_methods.len];
            const implementations = graph.function_refs.items[descriptor.methods.start..][0..descriptor.methods.len];
            if (methods.len != implementations.len) return error.InvalidInterface;
            const regions = ContractRegions{ .graph = graph, .mappings = descriptor.domains, .captures = descriptor.captures };
            for (methods, implementations) |registry, implementation| {
                const method = graph.virtual_registries.items[@intFromEnum(registry)];
                const contract = method.safety_contract orelse return error.UnsupportedVirtual;
                const publication = try self.inferFlow(implementation);
                const actual = graph.function(implementation);
                // Access through a named root is established at erasure. A
                // projected capture needs a corresponding public role first.
                for (contract.access_bounds) |bound| {
                    if (bound.projections.len != 0) {
                        if (bound.input_index >= actual.input.len) return error.InvalidInterface;
                        const ty = graph.fields.items[actual.input.start + bound.input_index].ty;
                        if (!reservedSource(graph, ty, bound)) return error.UnsupportedVirtual;
                    }
                    if (bound.domain_index == null) continue;
                    for (try regions.paths(bound.domain_index)) |path| {
                        if (path.nested_domain != null or (path.fields.len != 0 and method.effect_model == null)) return error.UnsupportedVirtual;
                    }
                }
                if (method.effect_inputs.len != 0 and contract.relocations.len != 0) {
                    try self.verifyMoves(publication, actual, contract, method.effect_inputs, method.receiver_input_index);
                    continue;
                }
                if (method.effect_model) |id|
                    try self.verifySpecification(publication, actual, contract, regions, method.receiver_input_index, id);
                try self.verifyMethod(publication, actual, contract, regions, if (method.effect_model == null) .erased else .retained);
            }
        }

        // Only unconditional reference fields form a removable frame.
        // Its presence is witnessed by an outer observation, never by
        // the authority reached through a second load.
        fn receiverRole(graph: *const Graph.GlobalSemanticGraph, inputs: []const Port, receiver: Graph.GlobalBindingId) ?EffectSummary.CaptureFrame {
            var first: ?u32 = null;
            var end: u32 = 0;
            var anchor: ?u32 = null;
            for (inputs, 0..) |port, i| {
                if (port.binding != receiver or port.projections.len == 0) continue;
                if (port.projections.len < 2 or port.projections[0] != .dereference) return null;
                if (first == null) first = @intCast(i) else if (end != i) return null;
                if (i == first.? or !sameProjectionPath(inputs[i - 1].projections, port.projections)) {
                    for (port.projections[1..]) |step| if (step != .field and step != .dereference) return null;
                    if (value_shape.describe(graph, layout_ports.declaredType(graph, port) catch return null) != .reference) return null;
                }
                end = @intCast(i + 1);
                switch (port.property.kind) {
                    .generation => {
                        if (anchor == null or inputs[anchor.?].projections.len > port.projections.len)
                            anchor = @intCast(i);
                    },
                    .authority, .read_authority, .generation_snapshot, .backing_valid, .reference_origin, .occupancy => {},
                    else => return null,
                }
            }
            return .{ .first = first orelse return null, .end = end, .anchor = anchor orelse return null };
        }

        // A service may be its own terminal capability. Keep all the
        // capability's checks and identify only the returned observation.
        // Match paths, independent of which traversal was requested first.
        fn directFrame(self: *Publisher, spec: *const FunctionEffects, frame: EffectSummary.CaptureFrame) !EffectSummary.CaptureFrame {
            const service = spec.inputs[frame.anchor];
            var role = frame;
            role.first = frame.anchor;
            role.end = frame.anchor + 1;
            const direct = layout_ports.Capture.terminalIndex(service, spec.inputs) orelse return error.UnsupportedVirtualRole;
            if (!try self.erasedCapture(spec, role.anchor)) return error.UnsupportedVirtualRole;
            role.direct = direct;
            const grant = spec.inputs[direct].property.region;
            for (spec.inputs[frame.first..frame.end], frame.first..) |port, i| {
                if (port.property.region == grant) continue;
                if (port.property.region != service.property.region) return error.UnsupportedVirtualRole;
                role.first = @min(role.first, @as(u32, @intCast(i)));
                role.end = @max(role.end, @as(u32, @intCast(i + 1)));
            }
            if (direct >= role.first and direct < role.end) return error.UnsupportedVirtualRole;
            return role;
        }

        // The public relation may return the observed identity as a
        // borrowed handle. It cannot grant a typed view of an unknown
        // representation, mutate the captured slot or change its grant.
        fn erasedCapture(self: *Publisher, spec: *const FunctionEffects, generation: usize) !bool {
            const region = spec.inputs[generation].property.region;
            var forwarded = false;
            for (spec.inputs, 0..) |input, i| {
                if (input.property.region != region) continue;
                switch (input.property.kind) {
                    .generation, .generation_snapshot, .backing_valid, .occupancy, .read_authority => {},
                    else => return false,
                }
                for (spec.effects.effects.items) |*effect| {
                    if (effect.has_normal_exit and !effect.exitPreservesEntry(i)) return false;
                }
            }
            for (spec.outputs, spec.inputs.len..) |output, i| {
                if (output.property.kind != .reference_origin) continue;
                const ty = try layout_ports.declaredType(self.graph, output);
                const leaf = value_shape.Value.fromType(self.graph, ty);
                if (leaf.carries_address) continue;
                if (leaf.shape == .reference and @import("../global/types.zig").isBuiltin(self.graph, leaf.shape.reference.child, .Any)) continue;
                if (leaf.shape != .virtual) return false;
                for (spec.effects.effects.items) |*effect| {
                    if ((effect.exitStorageCoordinate(i) orelse continue) == generation) forwarded = true;
                }
            }
            return forwarded;
        }

        // Refinement is inclusion of complete normal and violating effects.
        // Match parameter positions and paths, never local binding names.
        fn verifyModel(self: *Publisher, actual: *const FunctionEffects, body: Graph.BindingRange, spec: *const FunctionEffects, model: Graph.BindingRange, receiver: ?u32, bounds: []const AccessBound, bindings: []const @import("../primitives/schema.zig").ReceiverCapture) !void {
            const graph = self.graph;
            if (actual.worker != null or spec.worker != null or spec.open_domains.len != 0 or
                body.len != model.len or actual.results.len != spec.results.len or actual.open_domains.len != 0 or (receiver != null and receiver.? >= body.len))
                return error.UnsupportedVirtual;
            const a = graph.binding_refs.items[body.start..][0..body.len];
            const b = graph.binding_refs.items[model.start..][0..model.len];
            const omitted: ?EffectSummary.CaptureFrame = if (actual.inputs.len == spec.inputs.len) null else blk: {
                const index = receiver orelse return error.UnsupportedVirtualRole;
                const ty = value_shape.describe(graph, graph.binding(a[index]).ty);
                if (ty != .reference or actual.inputs.len > spec.inputs.len) return error.UnsupportedVirtualRole;
                var role = receiverRole(graph, spec.inputs, b[index]) orelse return error.UnsupportedVirtualRole;
                if (!value_shape.isPlainValue(graph, ty.reference.child))
                    role = try self.directFrame(spec, role);
                if (role.source(actual.inputs.len) != spec.inputs.len) return error.UnsupportedVirtualRole;
                break :blk role;
            };
            if (actual.outputs.len > spec.outputs.len or (omitted == null and actual.outputs.len != spec.outputs.len)) return error.UnsupportedVirtualRole;
            var granted: std.ArrayList(u32) = .empty;
            defer granted.deinit(self.allocator);
            // Match each public component to its declared private slot.
            // Rebase the model only if the two reduced layouts disagree.
            var permutation: std.ArrayList(Property) = .empty;
            defer permutation.deinit(self.allocator);
            for (actual.inputs, 0..) |left, port| {
                const index = std.mem.indexOfScalar(Graph.GlobalBindingId, a, left.binding) orelse return error.ContractModelNotProven;
                const from = if (omitted) |role| role.source(port) else port;
                const right = spec.inputs[from];
                if (index >= b.len or b[index] != right.binding) return error.UnsupportedVirtualRole;
                if (receiver != null and index == receiver.? and right.projections.len != 0) {
                    if (layout_ports.Capture.role(graph, right, spec.inputs)) |key| {
                        var capture = key;
                        capture.mapping = .{ .proof = bindings };
                        const direct = if (omitted) |role| role.direct != null else false;
                        const to = for (actual.inputs, 0..) |candidate, i| {
                            if (omitted != null and i != port) continue;
                            if (candidate.binding != left.binding or !sameProperty(candidate, right)) continue;
                            if (candidate.projections.len == 0 or candidate.projections[0] != .dereference) continue;
                            if (capture.accepts(candidate, 1, direct)) break i;
                        } else return error.ContractCaptureNotProven;
                        if (to != port) {
                            if (permutation.items.len == 0) {
                                try permutation.ensureTotalCapacity(self.allocator, spec.inputs.len + spec.outputs.len);
                                for (spec.inputs) |input| permutation.appendAssumeCapacity(input.property);
                                for (spec.outputs) |output| permutation.appendAssumeCapacity(output.property);
                            }
                            permutation.items[to] = right.property;
                        }
                    } else if (!samePort(left, right) or
                        !@import("../global/types.zig").equal(graph, try layout_ports.declaredType(graph, left), try layout_ports.declaredType(graph, right))) return error.UnsupportedVirtualRole;
                } else if (!samePort(left, right)) return error.UnsupportedVirtualRole;
                // Only an explicit write at dispatch guarantees this predicate.
                // A mutable type alone says nothing about suspended authority.
                if (left.projections.len == 0 and left.property.kind == .authority) {
                    for (bounds) |bound| {
                        if (bound.input_index == index and bound.write and bound.fields.len == 0 and bound.projections.len == 0)
                            try granted.append(self.allocator, @intCast(port));
                    }
                }
            }
            for (actual.outputs, spec.outputs[0..actual.outputs.len]) |left, right| {
                const index = std.mem.indexOfScalar(Graph.GlobalBindingId, actual.results, left.binding) orelse return error.ContractModelNotProven;
                if (index >= spec.results.len or spec.results[index] != right.binding or !samePort(left, right)) return error.ContractModelNotProven;
            }
            if (actual.effects.effects.items.len == 0) return;
            var reduced: EffectSummary.Closure = if (omitted) |role|
                try role.omitted(self.allocator, spec.effects.effects.items, spec.inputCount(), actual.effects.effects.items[0].ports)
            else if (permutation.items.len != 0)
                try spec.effects.projectUnusedInputs(self.allocator, permutation.items)
            else
                .{};
            defer reduced.deinit(self.allocator);
            const candidates = if (omitted == null and permutation.items.len == 0) spec.effects.effects.items else reduced.effects.items;
            for (actual.effects.effects.items) |*effect| {
                for (candidates) |*allowed| {
                    if (try effect.refinesContract(self.allocator, allowed, granted.items)) break;
                } else return error.ContractModelNotProven;
            }
        }

        fn sameProperty(a: Port, b: Port) bool {
            return a.property.kind == b.property.kind and a.stored_observation == b.stored_observation and
                a.receiver_role == b.receiver_role;
        }

        fn samePort(a: Port, b: Port) bool {
            return sameProperty(a, b) and layout_ports.sameProjectionPath(a.projections, b.projections);
        }

        const Proof = enum { retained, erased, cleanup };

        fn verifyMethod(self: *Publisher, publication: *const FunctionEffects, signature: Graph.Function, contract: MethodContract, regions: ContractRegions, proof: Proof) !void {
            const graph = self.graph;
            const erased = proof == .erased;
            // A lifecycle call binds the complete population to its owner
            // before retirement. No result or footprint is summarized in
            // ordinary coordinates across that extra boundary.
            if (publication.open_domains.len != 0 and
                (proof != .cleanup or contract.bounded_access or publication.results.len != 0))
                return error.UnsupportedVirtual;
            const rule = ResultRule.resolve(graph, contract, signature.output);
            if (contract.isolated or contract.general_conditions) return error.UnsupportedVirtual;
            // A capture dependency needs a retained graph that transports
            // the selected observation across the call.
            if (erased) {
                if (contract.domain_dependencies.len != 0) return error.UnsupportedVirtual;
                for (contract.outcomes) |outcome| if (outcome.domain_dependencies.len != 0) return error.UnsupportedVirtual;
            }
            inline for (@typeInfo(@TypeOf(contract)).@"struct".fields) |field| {
                if (comptime @typeInfo(field.type) == .pointer and
                    !std.mem.eql(u8, field.name, "access_bounds") and !std.mem.eql(u8, field.name, "outcomes") and !std.mem.eql(u8, field.name, "owned_outputs") and !std.mem.eql(u8, field.name, "dependencies") and !std.mem.eql(u8, field.name, "domain_dependencies") and !std.mem.eql(u8, field.name, "referents") and
                    !std.mem.eql(u8, field.name, "consumed_inputs") and !std.mem.eql(u8, field.name, "relocations") and !std.mem.eql(u8, field.name, "invalidates") and !std.mem.eql(u8, field.name, "transfers") and !std.mem.eql(u8, field.name, "execution_transfers") and !std.mem.eql(u8, field.name, "completed_executions"))
                {
                    if (@field(contract, field.name).len != 0) return error.UnsupportedVirtual;
                }
            }
            // Access bounds apply even to a method with no normal return.
            if (contract.bounded_access) {
                if (contract.invalidates.len != 0 or contract.relocations.len != 0) return error.UnsupportedVirtual;
            } else if (contract.access_bounds.len != 0) return error.UnsupportedVirtual;
            var writes = if (contract.bounded_access)
                try self.verifyAccess(publication, signature, contract, regions, erased)
            else
                std.DynamicBitSetUnmanaged{};
            defer writes.deinit(self.allocator);
            const inputs = graph.binding_refs.items[signature.input_bindings.start..][0..signature.input_bindings.len];
            for (contract.consumed_inputs) |ordinal| {
                if (ordinal >= inputs.len) return error.InvalidInterface;
                if (erased) return error.UnsupportedVirtual;
                if (proof == .cleanup and ordinal == 0) continue;
                const owner = findValuePort(publication.inputs, inputs[ordinal], &.{}, .custody) orelse return error.ContractConsumptionNotProven;
                for (publication.effects.effects.items) |*effect| {
                    if (effect.has_normal_exit and !effect.vacatesOwner(owner.property.region)) return error.ContractConsumptionNotProven;
                }
            }
            for (contract.referents) |ref| {
                if (ref.input_index >= inputs.len or ref.output_index >= publication.results.len) return error.InvalidInterface;
                if (!publication.provesExactReference(publication.results[ref.output_index], inputs[ref.input_index]))
                    return error.ContractReferentNotProven;
            }
            const allocator = self.allocator;
            // A transfer preserves the complete result, including each
            // capture. No fresh owner or extra dependency is implied.
            for (contract.transfers) |transfer| {
                if (transfer.input_index >= inputs.len or transfer.output_index >= publication.results.len) return error.InvalidInterface;
                const result = publication.results[transfer.output_index];
                if (!value_shape.transport(graph, graph.binding(result).ty).movesOwner()) return error.UnsupportedVirtual;
                if (!publication.provesForwardedResult(result, inputs[transfer.input_index]))
                    return error.ContractTransferNotProven;
            }
            if (erased and !contract.bounded_access)
                writes = try self.verifyAccess(publication, signature, contract, regions, true);
            for (contract.execution_transfers) |transfer| {
                if (transfer.input_index >= inputs.len or transfer.output_index >= publication.results.len) return error.InvalidInterface;
                try publication.proveExecutionTransfer(allocator, publication.results[transfer.output_index], inputs[transfer.input_index], null);
            }
            for (contract.completed_executions) |index| {
                if (index >= inputs.len) return error.InvalidInterface;
                try publication.proveExecutionCompletion(allocator, inputs[index], null);
            }
            if (contract.relocations.len != 0) return error.UnsupportedVirtual;
            for (publication.effects.effects.items) |*effect| {
                if (!effect.has_normal_exit) continue;
                if (erased and rule == null and (publication.outputs.len != signature.output.len or
                    (publication.outputs.len != 0 and !effect.exitIsBooleanConstant(publication.inputs.len, true)))) return error.UnsupportedVirtual;
                for (publication.inputs, 0..) |port, coordinate| {
                    const kind = port.property.kind;
                    if (kind == .value_custody or kind == .value_occupied or kind.isReceipt()) {
                        const index = std.mem.indexOfScalar(Graph.GlobalBindingId, inputs, port.binding) orelse return error.InvalidInterface;
                        if (dischargesInput(graph, publication, contract, @intCast(index))) {
                            if (kind.isReceipt() and effect.exitHasNoReceipt(coordinate)) continue;
                            if (kind == .value_occupied and effect.exitIsBooleanConstant(coordinate, false)) continue;
                            if (kind == .value_custody and try effect.exitProvesVacantCustody(allocator, coordinate, null)) continue;
                            return error.ContractTransferNotProven;
                        }
                    }
                    if (effect.exitPreservesEntry(coordinate)) continue;
                    if (contract.consumed_inputs.len != 0) {
                        const ordinal = std.mem.indexOfScalar(Graph.GlobalBindingId, inputs, port.binding) orelse return error.InvalidInterface;
                        if (std.mem.indexOfScalar(u32, contract.consumed_inputs, @intCast(ordinal)) != null) {
                            if (port.projections.len == 0) switch (kind) {
                                .occupancy, .custody, .generation, .generation_snapshot => continue,
                                else => {},
                            } else if (proof == .cleanup and try retiredWithOwner(graph, port)) continue;
                        }
                    }
                    if (erased and kind != .occupancy) return error.ContractInputNotPreserved;
                    if (kind.isControl()) continue;
                    // An alias reflection grants no permission of its own.
                    // Every actual writer must pass this same loop.
                    if (effect.reflectsInputWrites(coordinate, publication.inputs.len)) continue;
                    // A plain store can establish occupancy without ending
                    // any generation. Only a declared target in a retained
                    // graph can publish this stronger postcondition. Check
                    // the generation, snapshot and grant independently.
                    if (kind == .occupancy and !erased and contract.bounded_access and writes.isSet(coordinate) and effect.exitIsBooleanConstant(coordinate, true)) {
                        const target = value_shape.describe(graph, try layout_ports.declaredType(graph, port));
                        if (target == .reference and value_shape.isPlainValue(graph, target.reference.child)) continue;
                    }
                    if (kind == .occupancy and port.projections.len == 0 and effect.exitIsBooleanConstant(coordinate, true)) {
                        for (contract.invalidates) |ordinal| {
                            if (ordinal >= inputs.len) return error.InvalidInterface;
                            if (inputs[ordinal] == port.binding) break;
                        } else return error.ContractInputNotPreserved;
                        continue;
                    }
                    return error.ContractInputNotPreserved;
                }
            }
            try self.proveVirtualOwnership(publication, contract.owned_outputs, null);
            for (contract.outcomes) |outcome| {
                if (outcome.input_index != null or outcome.input_dereference) return error.UnsupportedVirtual;
                inline for (@typeInfo(@TypeOf(outcome)).@"struct".fields) |field| {
                    if (comptime @typeInfo(field.type) == .pointer and !std.mem.eql(u8, field.name, "owned_outputs") and !std.mem.eql(u8, field.name, "dependencies") and !std.mem.eql(u8, field.name, "domain_dependencies") and !std.mem.eql(u8, field.name, "execution_transfers") and !std.mem.eql(u8, field.name, "completed_executions")) {
                        if (@field(outcome, field.name).len != 0) return error.UnsupportedVirtual;
                    }
                }
                const variant = outcome.variant_index orelse return error.UnsupportedVirtual;
                if (outcome.output_index >= publication.results.len) return error.InvalidInterface;
                const selected = publication.results[outcome.output_index];
                const active = for (publication.outputs, publication.inputs.len..) |port, coordinate| {
                    if (port.binding == selected and port.property.kind == .variant_tag and
                        port.projections.len == 1 and port.projections[0] == .variant and port.projections[0].variant == variant)
                        break coordinate;
                } else return error.UnsupportedVirtual;
                for (outcome.execution_transfers) |transfer| {
                    if (transfer.input_index >= inputs.len or transfer.output_index != outcome.output_index) return error.InvalidInterface;
                    try publication.proveExecutionTransfer(allocator, selected, inputs[transfer.input_index], active);
                }
                for (outcome.completed_executions) |index| {
                    if (index >= inputs.len) return error.InvalidInterface;
                    try publication.proveExecutionCompletion(allocator, inputs[index], active);
                }
                try self.proveVirtualOwnership(publication, outcome.owned_outputs, active);
            }
            try self.proveResults(publication, inputs, regions, contract, if (rule != null and rule.? == .construct) rule.?.construct else null);
        }

        fn ownership(contract: MethodContract, ordinal: u32, tag: ?u32) ?MethodContract.Ownership {
            var result: ?MethodContract.Ownership = null;
            for (contract.owned_outputs) |role| {
                if (role.output_index == ordinal) result = role;
            }
            if (tag) |variant| for (contract.outcomes) |outcome| {
                if (outcome.output_index != ordinal or outcome.variant_index != variant) continue;
                for (outcome.owned_outputs) |role| {
                    if (role.output_index == ordinal and (result == null or role.acquisition)) result = role;
                }
            };
            return result;
        }

        // A whole input permits its transitive dependencies. A named
        // region permits just the selected observation. Neither permission
        // follows from a locating read or a grant to access storage.
        fn allowResultSources(self: *Publisher, ports: []const Port, inputs: []const Graph.GlobalBindingId, regions: ContractRegions, clauses: anytype, output: usize, allowed: []bool) !void {
            for (clauses.dependencies) |dep| {
                if (dep.output_index != output) continue;
                if (dep.input_index >= inputs.len) return error.InvalidInterface;
                for (ports, 0..) |port, i| {
                    if (port.binding == inputs[dep.input_index]) allowed[i] = true;
                }
            }
            var steps: std.ArrayList(Projection) = .empty;
            defer steps.deinit(self.allocator);
            for (clauses.domain_dependencies) |dep| {
                if (dep.output_index != output) continue;
                if (dep.input.input_index >= inputs.len) return error.InvalidInterface;
                const binding = inputs[dep.input.input_index];
                for (try regions.paths(dep.input.domain_index)) |path| {
                    const target = try regions.referenceTarget(self.allocator, dep.input.input_index, binding, path, &.{}, false, &steps);
                    for (ports, 0..) |port, i| {
                        if (port.binding == binding and target.matches(port))
                            allowed[i] = true;
                    }
                }
            }
        }

        fn proveResults(self: *Publisher, publication: *const FunctionEffects, inputs: []const Graph.GlobalBindingId, regions: ContractRegions, contract: MethodContract, construction: ?value_shape.Construction) !void {
            const allocator = self.allocator;
            const allowed = try allocator.alloc(bool, publication.inputs.len + publication.outputs.len);
            defer allocator.free(allowed);
            results: for (publication.results, 0..) |result, ordinal| {
                // Exact forwarding already proves every result path
                // against its input, including conditional absence.
                for (contract.transfers) |transfer| {
                    if (transfer.output_index == ordinal) continue :results;
                }
                for (contract.referents) |reference| {
                    if (reference.output_index == ordinal) continue :results;
                }
                // Check the complement of declared outcomes too. An omitted
                // variant inherits only the unconditional permissions.
                const variants = variantCount(self.graph, self.graph.binding(result).ty);
                for (0..@max(1, variants)) |variant| {
                    @memset(allowed, false);
                    var active: ?usize = null;
                    for (publication.outputs, publication.inputs.len..) |port, coordinate| {
                        if (port.binding != result) continue;
                        if (port.property.kind == .variant_tag and port.projections.len == 1 and port.projections[0].variant == variant) active = coordinate;
                        // A fresh returned region has its own identity. Its
                        // parent observation is checked below like any leaf.
                        if (port.property.kind == .generation and Property.isLexicalRegion(port.property.region))
                            allowed[coordinate] = true;
                    }
                    if (construction != null and variants != 0 and active == null) return error.UnsupportedVirtual;
                    const role = ownership(contract, @intCast(ordinal), if (active == null) null else @intCast(variant));
                    const owns = role != null;
                    const acquired = if (role) |r| r.acquisition else false;
                    var receipts: usize = 0;
                    try self.allowResultSources(publication.inputs, inputs, regions, contract, ordinal, allowed);
                    if (active != null) for (contract.outcomes) |outcome| {
                        if (outcome.output_index != ordinal or outcome.variant_index.? != variant) continue;
                        try self.allowResultSources(publication.inputs, inputs, regions, outcome, ordinal, allowed);
                    };
                    for (publication.outputs, publication.inputs.len..) |port, coordinate| {
                        if (port.binding != result) continue;
                        // A closed result must account for every leaf. In particular,
                        // permission to own cannot supply a missing grant or receipt.
                        const live = if (construction) |shape| shape.hasToken(self.graph, @intCast(variant), port.projections) else false;
                        if (construction != null) switch (port.property.kind) {
                            .variant_tag => if (port.projections.len != 1) return error.UnsupportedVirtual,
                            .value_occupied, .value_custody => {},
                            .acquisition_receipt => if (live) {
                                if (!acquired) return error.ContractAcquisitionUndeclared;
                                receipts += 1;
                            },
                            else => return error.UnsupportedVirtual,
                        };
                        for (publication.effects.effects.items) |*effect| {
                            switch (port.property.kind) {
                                .acquisition_receipt => if (construction != null and !try effect.exitProvesAcquisition(allocator, coordinate, active, live))
                                    return error.ContractAcquisitionNotProven,
                                .value_occupied => if (construction != null and effect.has_normal_exit and !effect.exitIsBooleanConstant(coordinate, true))
                                    return error.UnsupportedVirtual,
                                .reference_origin, .generation_snapshot => if (!try effect.exitUsesOnly(allocator, coordinate, active, allowed))
                                    return error.ContractDependencyNotProven,
                                .value_custody, .custody => {
                                    if (construction == null and owns) continue;
                                    if (live) {
                                        if (!owns or !try effect.exitProvesFreshCustody(allocator, coordinate, active))
                                            return error.ContractOwnershipNotProven;
                                    } else if (!try effect.exitProvesVacantCustody(allocator, coordinate, active))
                                        return error.ContractOwnershipNotProven;
                                },
                                else => {},
                            }
                        }
                    }
                    // A single role identifies one authority. Splitting it
                    // across several outputs would require distinctness proof.
                    if (acquired and receipts != 1) return error.ContractAcquisitionNotProven;
                }
            }
        }

        fn proveVirtualOwnership(self: *Publisher, publication: *const FunctionEffects, outputs: []const MethodContract.Ownership, active: ?usize) !void {
            for (outputs) |role| {
                const output = role.output_index;
                if (output >= publication.results.len) return error.InvalidInterface;
                const binding = publication.results[output];
                const coordinate = for (publication.outputs, publication.inputs.len..) |port, index| {
                    if (port.binding == binding and port.property.kind == .value_custody) break index;
                } else return error.ContractOwnershipNotProven;
                for (publication.effects.effects.items) |*effect| {
                    if (!try effect.exitProvesFreshCustody(self.allocator, coordinate, active))
                        return error.ContractOwnershipNotProven;
                }
            }
        }

        // A handle exposes an observation. Only a further dereference
        // exposes its receiver's private layout. Propagate both demands
        // independently through local copies and ordinary call boundaries.
        const Traversal = @import("place.zig").PlaceFor(Graph.GlobalBindingId);
        const Traversals = std.array_hash_map.Custom(Traversal, ?Graph.GlobalTypeId, struct {
            pub fn hash(_: @This(), key: Traversal) u32 {
                var h = std.hash.Wyhash.init(0);
                std.hash.autoHashStrat(&h, key, .Deep);
                return @truncate(h.final());
            }
            pub fn eql(_: @This(), a: Traversal, b: Traversal, _: usize) bool {
                return a.eql(b);
            }
        }, true);

        fn traversalDepth(path: []const Projection) usize {
            var depth = path.len;
            while (depth > 0 and path[depth - 1] != .dereference) depth -= 1;
            return depth;
        }

        // Key the public layout by the complete path to the receiver,
        // never by the containing argument or a concrete implementation.
        fn requestReceiver(graph: *const Graph.GlobalSemanticGraph, arena: std.mem.Allocator, traversed: *Traversals, operand: Site, suffix: []const Projection, receiver: ?Graph.GlobalTypeId) !void {
            var path: std.ArrayList(Projection) = .empty;
            const binding = try structuralPlace(graph, arena, operand, suffix, &path) orelse return;
            try traversed.put(arena, .{ .root = binding }, null);
            if (path.items.len == 0 and receiver == null) return;
            try path.append(arena, .dereference);
            const item = try traversed.getOrPut(arena, .{ .root = binding, .projections = path.items });
            if (item.found_existing and item.value_ptr.* != receiver) return error.UnsupportedVirtual;
            item.value_ptr.* = receiver;
        }

        fn demandForwardedPointees(self: *Publisher, graph: *const Graph.GlobalSemanticGraph, allocator: std.mem.Allocator, input: Site, target: ?Graph.GlobalFunctionId, traversed: *Traversals) !void {
            if (target) |id| {
                const function = graph.function(id);
                if (function.safety_primitive != .relocate and !function.safety_primitive.isExecutionLoan() and (!function.safety_primitive.checksBody() or function.body == null)) return;
            }
            const packet = graph.node(input).content;
            if (packet != .struct_value_literal) return;
            const fields = packet.struct_value_literal.fields;
            const arguments = graph.value_fields.items[fields.start..][0..fields.len];
            for (arguments, 0..) |argument, ordinal| {
                const node = graph.node(argument.value);
                const source = if (node.content == .address_of) graph.node(node.content.address_of).content else node.content;
                const shape = value_shape.describe(graph, node.ty orelse continue);
                const indirect = shape == .reference;
                const value = if (indirect) value_shape.describe(graph, shape.reference.child) else shape;
                if (source == .binding_use and ((value == .virtual and target == null) or (indirect and node.content == .binding_use and
                    (value_shape.containsObservation(graph, shape.reference.child) or value_shape.containsCustody(graph, shape.reference.child)))))
                    try traversed.put(allocator, .{ .root = source.binding_use }, null);
                const id = target orelse continue;
                if (value != .virtual and value != .record) continue;
                if (value == .record and !value_shape.containsObservation(graph, if (indirect) shape.reference.child else node.ty.?)) continue;
                const callee = try self.discoverFlow(id) orelse continue;
                const bindings = graph.function(id).input_bindings;
                if (ordinal >= bindings.len) return error.InvalidInterface;
                const formal = graph.binding_refs.items[bindings.start + ordinal];
                for (callee.inputs) |port| {
                    if (port.binding != formal) continue;
                    if (source == .binding_use and value == .virtual and port.property.kind == .generation)
                        try traversed.put(allocator, .{ .root = source.binding_use }, null);
                    const depth = traversalDepth(port.projections);
                    if (depth == 0) continue;
                    try requestReceiver(graph, allocator, traversed, argument.value, port.projections[0 .. depth - 1], port.receiver_role);
                }
            }
        }

        // Compose a caller selection with a formal path. An explicit address
        // cancels exactly one dereference. Remaining traversals stay visible
        // on the boundary and still require separate access checks.
        fn structuralPlace(graph: *const Graph.GlobalSemanticGraph, allocator: std.mem.Allocator, operand: Site, suffix: []const Projection, path: *std.ArrayList(Projection)) !?Graph.GlobalBindingId {
            try path.appendSlice(allocator, suffix);
            std.mem.reverse(Projection, path.items);
            var current = operand;
            while (true) switch (graph.node(current).content) {
                .struct_field_access => current = try peelFields(graph, current, .{ .allocator = allocator, .reverse = path }),
                .dereference => |load| {
                    try path.append(allocator, .dereference);
                    current = load.pointer;
                },
                .address_of => |target| {
                    if ((path.pop() orelse return null) != .dereference) return null;
                    current = target;
                },
                .move_value => |source| current = source,
                .binding_use => |binding| {
                    std.mem.reverse(Projection, path.items);
                    return binding;
                },
                else => return null,
            };
        }

        const AcquisitionFailure = @import("../primitives/schema.zig").AcquisitionFailure;
        const Acquisition = struct {
            outcome: Property,
            receipt: Property,
            failure: AcquisitionFailure,
        };

        fn nativeAcquisition(graph: *const Graph.GlobalSemanticGraph, expression: Site) ?struct {
            call: @FieldType(Graph.Node.Content, "function_call"),
            failure: AcquisitionFailure,
        } {
            const projection = callProjection(graph, expression);
            const node = graph.node(projection.site).content;
            if (projection.index != 0 or node != .function_call or node.function_call.callee_value != null) return null;
            const function = graph.function(node.function_call.callee);
            if (function.output.len != 1) return null;
            const failure = function.acquisition_failure orelse return null;
            const registry = @import("../primitives/registry.zig");
            if (registry.forPrimitive(function.safety_primitive).value != .raw_storage or
                (registry.memoryAccesses(function.safety_primitive) orelse return null).len != 0) return null;
            return .{ .call = node.function_call, .failure = failure };
        }

        fn acquisitionGuard(graph: *const Graph.GlobalSemanticGraph, expression: Site, acquisitions: *const std.AutoHashMapUnmanaged(Graph.GlobalBindingId, Acquisition)) ?struct { outcome: Property, success: bool } {
            const node = graph.node(expression).content;
            if (node != .comparison) return null;
            const compare = node.comparison;
            if (compare.operator != .equal and compare.operator != .not_equal) return null;
            const lhs = graph.node(compare.left).content;
            const rhs = graph.node(compare.right).content;
            const binding = if (lhs == .binding_use and rhs == .int_literal) lhs.binding_use else if (rhs == .binding_use and lhs == .int_literal) rhs.binding_use else return null;
            const literal = if (lhs == .int_literal) lhs.int_literal else rhs.int_literal;
            const acquisition = acquisitions.get(binding) orelse return null;
            if (literal != acquisition.failure.sentinel(graph.target.stdTarget())) return null;
            return .{ .outcome = acquisition.outcome, .success = compare.operator == .not_equal };
        }

        // Storage sizing may query a target before reaching its call.
        // Leave an unsupported invocation for the call site to diagnose.
        fn discoverTarget(self: *Publisher, site: Site) !?Graph.GlobalFunctionId {
            const graph = self.graph;
            const node = graph.node(site).content;
            if (node == .function_call and node.function_call.callee_value == null) return node.function_call.callee;
            if (node != .virtual_call) return null;
            const call = graph.virtual_calls.items[@intFromEnum(node.virtual_call)];
            return graph.virtual_registries.items[@intFromEnum(call.safety_methods)].effect_model;
        }

        fn resolveCall(self: *Publisher, site: Site, boundary: []const Port, snapshots: *Snapshots) !?ResolvedCall {
            const graph = self.graph;
            const node = graph.node(site).content;
            if (node == .function_call) {
                const call = node.function_call;
                if (call.callee_value != null) return null;
                const primitive = graph.function(call.callee).safety_primitive;
                switch (@import("../primitives/registry.zig").forPrimitive(primitive).value) {
                    .raw_storage => return error.UnsupportedAcquisition,

                    else => {},
                }
                if (!primitive.checksBody() and primitive != .relocate and !primitive.isExecutionLoan()) return null;
                return .{ .callee = call.callee, .input = call.input, .parameters = graph.function(call.callee).input };
            }
            if (node != .virtual_call) return null;
            const call = graph.virtual_calls.items[@intFromEnum(node.virtual_call)];
            const method = graph.virtual_registries.items[@intFromEnum(call.safety_methods)];
            const declared = method.safety_contract orelse return error.UnsupportedVirtual;
            const arguments = @import("../global/types.zig").fields(graph, call.input_type) orelse return error.UnsupportedVirtual;
            if ((call.self_permission == .concurrent and !declared.bounded_access) or
                method.contract_input_count != arguments.len or method.receiver_input_index != call.self_input_index or
                call.self_input_index >= arguments.len) return error.UnsupportedVirtual;
            const target = method.effect_model;
            const rule = if (target == null) try ResultRule.forCall(graph, call) else null;
            if (target == null and method.effect_inputs.len == 0)
                try self.checkErasedInterface(call, arguments, declared, rule);
            const parameters = if (target) |model| graph.function(model).input else arguments;
            return .{
                .callee = target,
                .input = call.input,
                .parameters = parameters,
                .capture = .{
                    .call = call,
                    .reference = try resolveReference(graph, self.allocator, boundary, snapshots, call.handle, &.{.dereference}),
                    .contract = declared,
                    .rule = rule,
                },
            };
        }

        fn requireFormalBacking(inputs: []const u32, address: ReferenceOperand) !void {
            if (std.mem.indexOfScalar(u32, inputs, address.region) == null) return error.UnsupportedStorageEstablishment;
        }

        fn validateBacking(inputs: []const u32, allocator: std.mem.Allocator, arena: std.mem.Allocator, reference: ReferenceOperand, site: Site, sites: *Sites, operations: *std.ArrayList(effect_instruction.Instruction)) !void {
            if (reference.originProperty() == null) return requireFormalBacking(inputs, reference);
            try operations.append(arena, .{ .operation = .{ .access_observation = .{
                .source = reference,
                .checked_inputs = inputs,
                .use = .{ .observe = try observationValidation(allocator, site, .read, sites) },
            } } });
        }

        // A generation can survive solely to reflect aliasing writes. A real
        // observation also requires backing_valid, retained by its check.
        // Transporting a raw address alone cannot establish that guarantee.
        fn hasBackingPort(inputs: []const Port, region: u32) bool {
            for (inputs) |input| if (input.property.region == region and input.property.kind == .backing_valid) return true;
            return false;
        }

        fn isAddressPort(graph: *const Graph.GlobalSemanticGraph, port: Port) !bool {
            return value_shape.Value.fromType(graph, try layout_ports.declaredType(graph, port)).carries_address;
        }

        fn bindSelected(allocator: std.mem.Allocator, origins: *std.ArrayList(?layout_ports.Selection), count: usize, port: usize, selected: layout_ports.Selection) !u32 {
            if (origins.items.len == 0) {
                try origins.resize(allocator, count);
                @memset(origins.items, null);
            }
            origins.items[port] = selected;
            return EffectSummary.discarded_result;
        }

        const ErasedReceiver = struct { contract: Graph.GlobalTypeId, optional: bool };

        fn bindReference(self: *Publisher, allocator: std.mem.Allocator, arena: std.mem.Allocator, ports: []const Property, callee: *const FunctionEffects, ordinal: usize, reference: ReferenceOperand, capture: ?ErasedReceiver, origins: *std.ArrayList(?layout_ports.Selection)) !u32 {
            const graph = self.graph;
            const inputs = callee.inputs;
            const formal = inputs[ordinal].property;
            if (formal.kind == .authority) {
                const shape = value_shape.describe(graph, try layout_ports.declaredType(graph, inputs[ordinal]));
                if (shape == .reference and shape.reference.mutability == .read_only) {
                    // A read loan can restrict write access held through
                    // other views. This confers no right to write here.
                    for (callee.effects.effects.items) |*effect| {
                        if (effect.has_normal_exit and !effect.exitPreservesEntry(ordinal)) break;
                    } else return EffectSummary.absent_input;
                    for (callee.effects.effects.items) |*effect| {
                        if (!try effect.onlySuspendsWrite(allocator, ordinal)) return error.UnsupportedProjection;
                    }
                }
            }
            var selected = reference;
            if (capture != null or inputs[ordinal].receiver_role != null) {
                if (reference.through) |member| {
                    if (layout_ports.Capture.role(graph, inputs[ordinal], inputs)) |role| {
                        var key = role;
                        if (capture) |receiver| key.contract = receiver.contract;
                        if (self.captures == null) self.captures = try layout_ports.CaptureIndex.init(self.allocator, graph);
                        key.mapping = .{ .dispatch = &self.captures.? };
                        selected.through = try member.withCapture(arena, key);
                    }
                }
            }
            const slot = try bindObservation(allocator, ports, inputs, 0, inputs.len, ordinal, selected, origins);
            if (((capture != null and capture.?.optional) or inputs[ordinal].receiver_role != null) and origins.items.len != 0) {
                if (origins.items[ordinal]) |*selection| selection.receiver_capture = graph;
            }
            return slot;
        }

        fn bindObservation(allocator: std.mem.Allocator, ports: []const Property, inputs: anytype, base: usize, count: usize, ordinal: usize, reference: ReferenceOperand, origins: *std.ArrayList(?layout_ports.Selection)) !u32 {
            const formal = inputs[ordinal].property;
            // Bind the snapshot directly. Resolve the referent against the
            // reaching storage versions only if the callee needs them.
            if (reference.originProperty()) |origin| {
                if (formal.kind != .generation_snapshot and !inputs[ordinal].stored_observation) {
                    var has_place = false;
                    var selected: layout_ports.Selection = .{ .origin = origin, .through = reference.through };
                    for (inputs, 0..) |other, index| {
                        if (other.property.region != formal.region) continue;
                        if (other.property.kind == .generation) has_place = true;
                        if (formal.kind == .generation and other.property.kind == .generation_snapshot and !other.stored_observation)
                            selected.snapshot = @intCast(base + index);
                    }
                    if (has_place) return bindSelected(allocator, origins, count, base + ordinal, selected);
                }
                // A pointer field stores an origin and a snapshot. These
                // two ports belong to the slot, not to the pointee above.
                if (reference.through) |member|
                    return bindSelected(allocator, origins, count, base + ordinal, .{ .origin = origin, .member = member });
            }
            return referenceCoordinate(ports, reference, formal.kind);
        }

        fn referenceCoordinate(ports: []const Property, reference: ReferenceOperand, kind: Property.Kind) !u32 {
            if (reference.through != null) return error.UnsupportedProjection;
            const property: Property = switch (kind) {
                .generation_snapshot => reference.observation,
                .reference_origin, .backing_valid => .{ .kind = kind, .region = reference.bundle_region orelse reference.region },
                else => .{ .kind = kind, .region = reference.region },
            };
            return propertyCoordinate(ports, property);
        }

        fn propertyCoordinate(ports: []const Property, property: Property) !u32 {
            for (ports, 0..) |candidate, index| {
                if (std.meta.eql(property, candidate)) return @intCast(index);
            }
            return error.UnsupportedBody;
        }

        pub fn workerTarget(graph: *const Graph.GlobalSemanticGraph, argument: Site) !Graph.GlobalFunctionId {
            const address = graph.node(argument).content;
            const target = if (address == .binding_use) blk: {
                const binding = graph.binding(address.binding_use);
                if (binding.mutability != .constant) return error.UnsupportedExecution;
                break :blk graph.node(binding.initialization orelse return error.UnsupportedExecution).content;
            } else address;
            if (target != .function_address) return error.UnsupportedExecution;
            return target.function_address;
        }

        pub fn selectedCallArguments(graph: *const Graph.GlobalSemanticGraph, input: Site, signature: Graph.FieldRange) ![]const Graph.ValueField {
            const node = graph.node(input).content;
            if (node != .struct_value_literal) return error.UnsupportedBody;
            const literal = node.struct_value_literal;
            if (literal.fields.len != signature.len) return error.UnsupportedBody;
            const arguments = graph.value_fields.items[literal.fields.start..][0..literal.fields.len];
            // Lexical candidates are metadata. Check that the selected
            // fields already cover the complete signature used by codegen.
            const fields = graph.fields.items[signature.start..][0..signature.len];
            for (fields, arguments) |field, argument| {
                if (!std.mem.eql(u8, graph.text(field.name), graph.text(argument.name)))
                    return error.UnsupportedBody;
            }
            return arguments;
        }

        fn namedArgument(graph: *const Graph.GlobalSemanticGraph, arguments: []const Graph.ValueField, formal_name: Graph.StringRange) !Site {
            const name = graph.text(formal_name);
            for (arguments) |argument| {
                if (std.mem.eql(u8, name, graph.text(argument.name))) return argument.value;
            }
            return error.UnsupportedBody;
        }

        fn booleanCheck(region: u32, kind: Property.Kind) effect_instruction.Instruction.PropertyOperation {
            return .{ .target = .{ .region = region, .kind = kind }, .action = .{ .require = true } };
        }

        fn appendAccessCheck(
            allocator: std.mem.Allocator,
            sites: *Sites,
            operations: *std.ArrayList(effect_instruction.Instruction),
            site: ?Site,
            step: u32,
            operation: effect_instruction.Instruction.PropertyOperation,
        ) !void {
            const diagnostic = try recordDiagnostic(allocator, sites, site, step);
            try operations.append(allocator, .{ .operation = .{ .property = operation }, .diagnostic = diagnostic });
        }

        const CallProjection = @import("structured_flow.zig").CallProjection;
        const callProjection = @import("structured_flow.zig").callProjection;

        fn checkedObservationCall(graph: *const Graph.GlobalSemanticGraph, site: Site) ?@FieldType(Graph.Node.Content, "function_call") {
            const node = graph.node(site).content;
            if (node != .function_call or node.function_call.callee_value != null) return null;
            const callee = graph.function(node.function_call.callee);
            const registry = @import("../primitives/registry.zig");
            if (callee.output.len != 1) return null;
            switch (registry.forPrimitive(callee.safety_primitive).value) {
                .reference_view => if (registry.preservesReferenceStorage(graph, callee)) return null,
                .execution_input, .depend_on, .restrict_reference, .inherited_reference, .inherited_storage, .fresh_storage, .selected_storage, .opaque_move_out => {},
                else => return null,
            }
            return node.function_call;
        }

        // A storage selection retains how its root is reached. A projection
        // selects within that storage and does not create an observation.
        const StorageOperand = union(enum) {
            direct: Site,
            indirect: Site,

            fn fromPlace(graph: *const Graph.GlobalSemanticGraph, site: Site) StorageOperand {
                const node = graph.node(site).content;
                return if (node == .dereference) .{ .indirect = node.dereference.pointer } else .{ .direct = site };
            }

            fn resolvePlace(graph: *const Graph.GlobalSemanticGraph, site: Site, capture: ?ProjectionBuffer) !StorageOperand {
                var base = try peelFields(graph, site, capture);
                // Plain array elements inherit the containing place's
                // validity. An index never establishes disjointness.
                if (capture) |path| while (graph.node(base).content == .array_index) {
                    const element = graph.node(base).content.array_index;
                    if (!value_shape.isPlainValue(graph, element.array_type)) return error.UnsupportedProjection;
                    try path.reverse.append(path.allocator, .dynamic_index);
                    base = try peelFields(graph, element.array_ptr, capture);
                };
                return fromPlace(graph, base);
            }

            fn selected(graph: *const Graph.GlobalSemanticGraph, snapshots: *const Snapshots, operand: Site, capture: ?ProjectionBuffer) !StorageOperand {
                if (snapshots.atOperand(graph, operand)) |slot| {
                    const selection = slot.selection orelse return error.UnsupportedCleanup;
                    if (capture) |path| try path.reverse.appendSlice(path.allocator, selection.reverse);
                    return .{ .indirect = selection.base };
                }
                const node = graph.node(operand).content;
                if (node != .address_of) return .{ .indirect = operand };
                return resolvePlace(graph, node.address_of, capture);
            }

            fn fromAddress(graph: *const Graph.GlobalSemanticGraph, site: Site) StorageOperand {
                const node = graph.node(site).content;
                return if (node == .address_of) fromPlace(graph, node.address_of) else .{ .indirect = site };
            }
        };

        const Store = struct {
            target: StorageOperand,
            value: Site,
            selection: ?Selection = null,

            fn resolveTarget(self: Store, graph: *const Graph.GlobalSemanticGraph, path: ProjectionBuffer) !StorageOperand {
                if (self.selection) |selection| try path.reverse.append(path.allocator, selection.projection());
                return switch (self.target) {
                    .indirect => self.target,
                    .direct => |target| StorageOperand.resolvePlace(graph, target, path),
                };
            }

            const Selection = union(enum) {
                field: u32,
                index: Site,

                fn projection(self: Selection) Projection {
                    return switch (self) {
                        .field => |index| .{ .field = index },
                        .index => .dynamic_index,
                    };
                }
            };
        };

        fn editsSealedValue(graph: *const Graph.GlobalSemanticGraph, operation: @FieldType(Graph.Node, "content")) bool {
            const types = @import("../global/types.zig");
            var place = switch (operation) {
                .struct_field_store => |store| blk: {
                    const pointer = graph.node(store.struct_ptr);
                    const shape = value_shape.describe(graph, pointer.ty orelse return false);
                    if (shape == .reference and types.receiptKind(graph, shape.reference.child) == .execution) return true;
                    if (pointer.content != .address_of) return false;
                    break :blk pointer.content.address_of;
                },
                .address_of, .move_value => |value| value,
                else => return false,
            };
            while (graph.node(place).content == .struct_field_access) {
                place = graph.node(place).content.struct_field_access.value;
                if (types.receiptKind(graph, graph.node(place).ty orelse return false) == .execution) return true;
            }
            return false;
        }

        fn storeOperand(graph: *const Graph.GlobalSemanticGraph, site: Site) ?Store {
            return switch (graph.node(site).content) {
                .pointer_assignment => |write| pointerStore(graph, write.pointer, write.value),
                .struct_field_store => |write| .{
                    .target = StorageOperand.fromAddress(graph, write.struct_ptr),
                    .value = write.value,
                    .selection = .{ .field = write.field_index },
                },
                .array_store => |write| arrayStore(graph, write.array_ptr, write.index, write.value),
                else => null,
            };
        }

        fn pointerStore(graph: *const Graph.GlobalSemanticGraph, pointer: Site, value: Site) ?Store {
            const address = graph.node(pointer).content;
            if (address != .address_of) return .{ .target = .{ .indirect = pointer }, .value = value };
            return switch (graph.node(address.address_of).content) {
                .struct_field_access => |field| .{
                    .target = StorageOperand.fromPlace(graph, field.value),
                    .value = value,
                    .selection = .{ .field = field.field_index },
                },
                .array_index => |element| arrayStore(graph, element.array_ptr, element.index, value),
                .binding_use => .{ .target = .{ .indirect = pointer }, .value = value },
                else => null,
            };
        }

        fn arrayStore(graph: *const Graph.GlobalSemanticGraph, array: Site, index: Site, value: Site) Store {
            // The graph retains the array expression, including a projected
            // place or an explicit dereference. Preserve the same root as
            // an ordinary field selection. Synthetic projections used by
            // cleanup may already hold an address.
            const ty = graph.node(array).ty;
            return .{
                .target = if (ty != null and value_shape.describe(graph, ty.?) == .reference)
                    StorageOperand.fromAddress(graph, array)
                else
                    StorageOperand.fromPlace(graph, array),
                .selection = .{ .index = index },
                .value = value,
            };
        }

        const ValueWrite = struct {
            target: u32,
            operand: Site,
            kind: ValueFact,
            binding: ?Graph.GlobalBindingId = null,
            field: ?[]const Projection = null,
            layout: ?[]const OperandPort = null,

            fn valueType(self: ValueWrite, graph: *const Graph.GlobalSemanticGraph) !Graph.GlobalTypeId {
                if (self.binding) |binding| return graph.binding(binding).ty;
                return graph.node(self.operand).ty orelse error.UnsupportedBody;
            }

            fn output(self: ValueWrite, values: []const Port, path: []const Projection, kind: Property.Kind) ?Property {
                if (self.layout) |layout| return (findValuePort(layout, self.operand, path, kind) orelse return null).property;
                return (findValuePort(values, self.binding orelse return null, path, kind) orelse return null).property;
            }

            fn moveFrom(self: ValueWrite, allocator: std.mem.Allocator, values: []const Port, source: anytype, carrier: @FieldType(Transfer, "carrier"), site: Site, sites: *Sites, operations: *std.ArrayList(effect_instruction.Instruction)) !void {
                if (self.field != null or (self.kind != .owner and !(self.kind == .reference and carrier == .value)))
                    return error.UnsupportedProjection;
                const move: Transfer = .{
                    .carrier = carrier,
                    .source = try recordDiagnostic(allocator, sites, site, DiagnosticSite.move_occupancy_step),
                    .destination = try recordDiagnostic(allocator, sites, site, DiagnosticSite.cleanup_retirement_step),
                };
                if (self.layout) |layout| {
                    try transferEvaluated(allocator, source, OperandPort.view(layout, self.operand, &.{}), move, operations);
                } else {
                    try transferEvaluated(allocator, source, Port.view(values, self.binding.?, &.{}), move, operations);
                }
            }
        };

        fn captureWrite(graph: *const Graph.GlobalSemanticGraph, snapshots: *const Snapshots, consumer: ?usize, operand: Site) !?ValueWrite {
            const value = snapshots.values.get(.{ .consumer = consumer, .expression = operand }) orelse return null;
            const ty = graph.node(operand).ty orelse return error.UnsupportedBody;
            const transport = value_shape.transport(graph, ty);
            if (!transport.carriesState() and valueFact(graph, ty) == null) return error.UnsupportedBody;
            return .{
                .target = value.coordinate,
                .operand = operand,
                .kind = writableFact(graph, ty),
                .layout = if (value.layout.len > 0) value.layout else null,
            };
        }

        fn writableFact(graph: *const Graph.GlobalSemanticGraph, ty: Graph.GlobalTypeId) ValueFact {
            const layout = value_shape.transport(graph, ty);
            if (layout.copiesObservations()) return .reference;
            if (layout.movesOwner()) return .owner;
            return valueFact(graph, ty).?;
        }

        fn valueWrite(allocator: std.mem.Allocator, graph: *const Graph.GlobalSemanticGraph, block: @import("structured_flow.zig").Flow.Block, locals: *const std.AutoHashMapUnmanaged(Graph.GlobalBindingId, u32), ports: []const Property, values: []const Port) !?ValueWrite {
            if (block.bindingWrite(graph)) |write| {
                const coordinate = locals.get(write.binding) orelse {
                    if (block.operand != .original) return error.UnsupportedBody;
                    return null;
                };
                const kind = writableFact(graph, graph.binding(write.binding).ty);
                if (block.operand == .replacement and kind != .owner) return error.UnsupportedReplacement;
                return .{ .target = coordinate, .binding = write.binding, .operand = write.value, .kind = kind };
            }
            const store = storeOperand(graph, block.action.statement) orelse return null;
            const selection = store.selection orelse return null;
            if (selection != .field or store.target != .direct) return null;
            const base = store.target.direct;
            const ty = value_shape.projectedType(graph, graph.node(base).ty orelse return null, selection.projection()) orelse return null;
            return fieldWrite(allocator, graph, base, selection.field, ty, store.value, locals, ports, values);
        }

        const ProjectionBuffer = struct {
            allocator: std.mem.Allocator,
            reverse: *std.ArrayList(Projection),
        };

        // Resolve structural selections up to the next value or storage
        // traversal. A single-result call's output envelope is not a field of
        // the transported value.
        fn peelFields(graph: *const Graph.GlobalSemanticGraph, site: Site, capture: ?ProjectionBuffer) !Site {
            var current = site;
            while (graph.node(current).content == .struct_field_access) {
                const field = graph.node(current).content.struct_field_access;
                current = field.value;
                if (capture) |path| {
                    try path.reverse.append(path.allocator, .{ .field = field.field_index });
                }
            }
            return current;
        }

        fn fieldWrite(allocator: std.mem.Allocator, graph: *const Graph.GlobalSemanticGraph, base: Site, field_index: u32, ty: Graph.GlobalTypeId, value: Site, locals: *const std.AutoHashMapUnmanaged(Graph.GlobalBindingId, u32), ports: []const Property, values: []const Port) !?ValueWrite {
            var path: std.ArrayList(Projection) = .empty;
            defer path.deinit(allocator);
            try path.append(allocator, .{ .field = field_index });
            const root = graph.node(try peelFields(graph, base, .{ .allocator = allocator, .reverse = &path })).content;
            std.mem.reverse(Projection, path.items);
            if (root != .binding_use) return null;
            const binding = root.binding_use;
            if (!locals.contains(binding)) return null;
            const record = value_shape.supportsRecordStore(graph, ty);
            const kind: ValueFact = if (record or value_shape.describe(graph, ty) == .reference)
                .reference
            else if (valueFact(graph, ty) == .initialization)
                .initialization
            else
                return null;
            const key: Property.Kind = if (record) .generation else if (kind == .reference) .reference_origin else .local_control;
            // A whole assignment covers every materialized descendant.
            // Use one existing path as the stable prefix for that transfer.
            for (values) |port| {
                if (port.binding != binding or port.relativeTo(path.items) == null) continue;
                if (port.property.kind != key and !(record and port.property.kind == .value_occupied)) continue;
                if (!record and port.projections.len != path.items.len) continue;
                return .{
                    .target = try propertyCoordinate(ports, port.property),
                    .operand = value,
                    .kind = kind,
                    .binding = binding,
                    .field = port.projections[0..path.items.len],
                };
            }
            return null;
        }
    };

    // Diagnostic identities participate in effect inclusion. Assign the
    // same identity across alternatives before entering the flow worklist.
    const Sites = std.AutoArrayHashMapUnmanaged(DiagnosticSite, void);

    fn internSite(allocator: std.mem.Allocator, sites: *Sites, site: DiagnosticSite) !DiagnosticId {
        const entry = try sites.getOrPut(allocator, site);
        return @enumFromInt(std.math.cast(u32, entry.index) orelse return error.GraphTooLarge);
    }

    fn compactDiagnostics(allocator: std.mem.Allocator, effects: []EffectSummary, sites: []const DiagnosticSite) ![]DiagnosticSite {
        if (sites.len == 0) return &.{};
        var live: Sites = .empty;
        defer live.deinit(allocator);
        var remap: DiagnosticProjection = .{ .sites = &live, .source_sites = sites, .call = null };
        for (effects) |*effect| {
            if (effect.hasExclusiveRoots()) {
                for (effect.checks.items, 0..) |check, index| {
                    const origin = check.origin orelse continue;
                    effect.setDiagnosticOrigin(index, try DiagnosticProjection.resolve(&remap, allocator, origin));
                }
                continue;
            }
            const rebound = try effect.bindDiagnostics(allocator, .{ .context = &remap, .resolve = DiagnosticProjection.resolve });
            effect.deinit(allocator);
            effect.* = rebound;
        }
        return allocator.dupe(DiagnosticSite, live.keys());
    }

    fn recordDiagnostic(allocator: std.mem.Allocator, sites: *Sites, site: ?Site, step: u32) !DiagnosticId {
        return internSite(allocator, sites, .{ .operation = site, .call = null, .step = step });
    }

    const DiagnosticProjection = struct {
        sites: *Sites,
        source_sites: []const DiagnosticSite,
        call: ?Site,

        fn resolve(raw: *anyopaque, allocator: std.mem.Allocator, origin: DiagnosticId) anyerror!DiagnosticId {
            const self: *DiagnosticProjection = @ptrCast(@alignCast(raw));
            var site = self.source_sites[@intFromEnum(origin)];
            // A primitive has no body site. Its first application is the
            // operation itself. Keep the next call site to distinguish two
            // uses of the same helper without retaining the whole stack.
            if (site.operation == null) {
                site.operation = self.call;
            } else if (site.call == null) {
                site.call = self.call;
            }
            return internSite(allocator, self.sites, site);
        }
    };
};

test "compositional alternatives share one diagnostic identity without conflating call sites or obligations" {
    const R = FunctionEffects;
    const allocator = std.testing.allocator;
    var sites: R.Sites = .empty;
    defer sites.deinit(allocator);
    const origin: DiagnosticId = @enumFromInt(0);
    var projection: R.DiagnosticProjection = .{
        .sites = &sites,
        .source_sites = &.{
            .{ .operation = @enumFromInt(3), .call = null, .step = R.DiagnosticSite.read_backing_step },
            .{ .operation = @enumFromInt(3), .call = null, .step = R.DiagnosticSite.read_generation_step },
        },
        .call = @enumFromInt(7),
    };
    const first = try R.DiagnosticProjection.resolve(&projection, allocator, origin);
    const other_step = try R.DiagnosticProjection.resolve(&projection, allocator, @enumFromInt(1));
    try std.testing.expect(first != other_step);
    try std.testing.expectEqual(first, try R.DiagnosticProjection.resolve(&projection, allocator, origin));
    projection.call = @enumFromInt(8);
    try std.testing.expect(first != try R.DiagnosticProjection.resolve(&projection, allocator, origin));
    try std.testing.expectEqual(@as(usize, 3), sites.count());
}
