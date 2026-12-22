//! Lower structured semantic flow into parametric safety effects.
const std = @import("std");
const relocation = @import("effect_lowering.zig");
const effect_instruction = @import("effect_instruction.zig");
const Property = effect_instruction.Property;
const ReferenceOperand = effect_instruction.ObservationSource;
const DiagnosticId = effect_instruction.DiagnosticId;
const semantics = @import("relocation_semantics.zig");
const value_shape = @import("value_shape.zig");
const Projection = @import("place.zig").Projection;
const region_width = semantics.properties_per_region;
const EffectSummary = @import("effect_summary.zig").EffectSummary;

// Publisher owns the production flow cache. The relocation-only evaluator
// at the end of this file is used by differential tests.
pub const ReducedRelocations = struct {
    const Graph = @import("../global/graph.zig");
    const Site = Graph.GlobalNodeId;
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
        pub const execution_required_step = std.math.maxInt(u32) - 29;
        pub const receipt_required_step = std.math.maxInt(u32) - 18;
        pub const result_vacancy_step = std.math.maxInt(u32) - 32;
        pub const result_required_step = std.math.maxInt(u32) - 33;
        pub const receipt_vacancy_step = std.math.maxInt(u32) - 17;
        pub const write_occupancy_step = std.math.maxInt(u32) - 16;
        pub const domain_required_step = std.math.maxInt(u32) - 28;
        pub const slot_required_step = std.math.maxInt(u32) - 27;
        pub const destroy_occupancy_step = std.math.maxInt(u32) - 26;
        pub const cleanup_retirement_step = std.math.maxInt(u32) - 25;
        pub const separation_step = @import("relocation_semantics.zig").separation_step;
    };

    const Snapshots = struct {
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
            owner: ?struct { region: u32, depth: usize } = null,

            fn resolveOwner(selection: *Selection, layout: []const FlowPublication.Port) void {
                const root = selection.source orelse return;
                const parent = FlowPublication.Port.placeRoot(layout, root.region) orelse return;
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
            copy_from: ?u32 = null,

            fn observed(self: Slot) !ReferenceOperand {
                const source = self.selection.?.source orelse return error.UnsupportedBody;
                return .{
                    .region = source.region,
                    .observation = .{ .region = self.region, .kind = .generation_snapshot },
                    .bundle_region = if (source.bundle_region != null) self.region else null,
                };
            }
        };
        coordinates: std.AutoHashMapUnmanaged(Graph.GlobalBindingId, Slot) = .empty,
        virtual_descriptors: std.AutoHashMapUnmanaged(Graph.GlobalBindingId, Graph.GlobalVirtualizeId) = .empty,
        aggregate_ports: []const FlowPublication.Port = &.{},
        checked_inputs: std.ArrayList(u32) = .empty,

        fn deinit(self: *Snapshots, allocator: std.mem.Allocator) void {
            self.checked_inputs.deinit(allocator);
            self.coordinates.deinit(allocator);
            self.virtual_descriptors.deinit(allocator);
        }
    };

    fn snapshot(snapshots: *const Snapshots, binding: Graph.GlobalBindingId, region: u32) Property {
        return .{ .region = if (snapshots.coordinates.get(binding)) |slot| slot.region else region, .kind = .generation_snapshot };
    }

    const Cache = std.AutoHashMapUnmanaged(*const relocation.RelocationSummary, *ReducedRelocations);

    pub const UnsupportedFlow = error{ UnsupportedBody, UnsupportedExecution, UnsupportedCleanup, UnsupportedReplacement, UnsupportedVirtual, UnsupportedForeign, UnsupportedAcquisition, UnsupportedStorageEstablishment, UnsupportedOpaquePayload, UnsupportedInheritedAccess, UnsupportedProjection, UnsupportedResultType, RecursiveEffect };

    /// Classify known lowering limitations separately from internal failures.
    pub fn unsupportedFlow(err: anyerror) ?UnsupportedFlow {
        return switch (err) {
            error.UnsupportedBody => error.UnsupportedBody,
            error.UnsupportedExecution => error.UnsupportedExecution,
            error.UnsupportedCleanup => error.UnsupportedCleanup,
            error.UnsupportedReplacement => error.UnsupportedReplacement,
            error.UnsupportedVirtual => error.UnsupportedVirtual,
            error.UnsupportedForeign => error.UnsupportedForeign,
            error.UnsupportedAcquisition => error.UnsupportedAcquisition,
            error.UnsupportedStorageEstablishment => error.UnsupportedStorageEstablishment,
            error.UnsupportedOpaquePayload => error.UnsupportedOpaquePayload,
            error.UnsupportedInheritedAccess => error.UnsupportedInheritedAccess,
            error.UnsupportedProjection => error.UnsupportedProjection,
            error.UnsupportedResultType => error.UnsupportedResultType,
            error.RecursiveEffect => error.RecursiveEffect,
            else => null,
        };
    }

    /// One publication session per immutable Semantic Graph.
    pub const Publisher = struct {
        const evidence = @import("../global/contract_evidence.zig");
        allocator: std.mem.Allocator,
        graph: *const Graph.GlobalSemanticGraph,
        flows: std.AutoHashMapUnmanaged(Graph.GlobalFunctionId, FlowEntry) = .empty,
        failure: ?LoweringFailure = null,
        annotations: ?*@import("annotations.zig").Annotations = null,
        erased_accesses: std.AutoHashMapUnmanaged(evidence.Operation, Graph.FieldRange) = .empty,

        pub const LoweringFailure = struct {
            function: Graph.GlobalFunctionId,
            site: ?Site = null,
        };

        const FlowEntry = union(enum) {
            pending,
            unsupported: struct { reason: UnsupportedFlow, failure: LoweringFailure },
            published: *FlowPublication,
        };

        pub fn init(allocator: std.mem.Allocator, graph: *const @import("../global/graph.zig").GlobalSemanticGraph) Publisher {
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
            self.erased_accesses.deinit(allocator);
            self.flows.deinit(allocator);
        }

        pub fn inferFlow(self: *Publisher, function: Graph.GlobalFunctionId) !*const FlowPublication {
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
            const publication = try allocator.create(FlowPublication);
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

        fn compileFlow(self: *Publisher, function: Graph.GlobalFunctionId) anyerror!FlowPublication {
            const allocator = self.allocator;
            const graph = self.graph;
            const signature = graph.function(function);
            if (signature.output.len != signature.output_bindings.len or signature.input.len != signature.input_bindings.len)
                return error.UnsupportedBody;
            const input = graph.binding_refs.items[signature.input_bindings.start..][0..signature.input_bindings.len];
            const results = graph.binding_refs.items[signature.output_bindings.start..][0..signature.output_bindings.len];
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
            var boundary: std.ArrayList(FlowPublication.Port) = .empty;
            defer boundary.deinit(allocator);
            var storage_formals: std.ArrayList(@import("../global/graph.zig").GlobalBindingId) = .empty;
            defer storage_formals.deinit(allocator);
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

            var paths: std.heap.ArenaAllocator = .init(allocator);
            errdefer paths.deinit();
            var next_region = storage_formals.items.len;
            if (signature.safety_primitive == .execution_lend) {
                if (input.len != 2 or storage_formals.items.len != 1 or results.len != 1) return error.InvalidInterface;
                const payload = value_shape.describe(graph, graph.binding(input[0]).ty).reference.child;
                try appendValuePorts(graph, allocator, paths.allocator(), input[0], payload, &next_region, &ports, &boundary, .lend);
                var sites: Sites = .empty;
                defer sites.deinit(allocator);
                var operations: std.ArrayList(effect_instruction.Instruction) = .empty;
                defer operations.deinit(allocator);
                // The native copy reads the packet synchronously. Only its
                // captured places remain lent after submission.
                const packet: ReferenceOperand = .{ .region = 0, .observation = .{ .region = 0, .kind = .generation_snapshot } };
                try requireLiveObservation(allocator, packet, null, &sites, &operations);
                try appendAccessCheck(allocator, &sites, &operations, null, DiagnosticSite.read_occupancy_step, booleanCheck(0, .occupancy));
                try appendAccessCheck(allocator, &sites, &operations, null, DiagnosticSite.read_authority_step, booleanCheck(0, .read_authority));
                const count = boundary.items.len;
                for (0..count) |i| {
                    const leaf = boundary.items[i];
                    if (leaf.property.kind != .generation or leaf.projections.len == 0) continue;
                    const region = leaf.property.region;
                    try requireLiveObservation(allocator, .{ .region = region, .observation = .{ .region = region, .kind = .generation_snapshot } }, null, &sites, &operations);
                    // The submitter can still copy the packet. Its bytes and
                    // each exclusive loan must be disjoint during that copy.
                    for (boundary.items[0..i]) |prior| {
                        if (prior.property.kind != .generation) continue;
                        try operations.append(allocator, .{
                            .operation = .{ .require_separation = .{ .relation = .overlap, .operands = .{ prior.property, leaf.property } } },
                            .diagnostic = try recordDiagnostic(allocator, &sites, null, DiagnosticSite.separation_step),
                        });
                    }
                    const pending: Property = .{ .region = region, .kind = .pending_execution };
                    try ports.append(allocator, pending);
                    try boundary.append(allocator, .{ .binding = leaf.binding, .projections = leaf.projections, .property = pending });
                }
                var outputs: std.ArrayList(FlowPublication.Port) = .empty;
                defer outputs.deinit(allocator);
                try appendValuePorts(graph, allocator, paths.allocator(), results[0], graph.binding(results[0]).ty, &next_region, &ports, &outputs, .result);
                const denied = try recordDiagnostic(allocator, &sites, null, DiagnosticSite.execution_required_step);
                const receipt = findValuePort(outputs.items, results[0], &.{}, .execution_receipt) orelse return error.InvalidInterface;
                // Result slots start vacant. Binding the call checks the actual destination.
                try operations.append(allocator, .{ .operation = .{ .property = .{ .target = receipt.property, .action = .clear_receipt } } });
                for (outputs.items) |port| {
                    if (port.property.kind == .value_custody)
                        try operations.append(allocator, .{ .operation = .{ .property = .{ .target = port.property, .action = .clear_custody } } });
                    const action: effect_instruction.Action = switch (port.property.kind) {
                        .value_occupied => .{ .set = true },
                        .value_custody => .acquire_custody,
                        .execution_receipt => .fresh,
                        else => return error.InvalidInterface,
                    };
                    try operations.append(allocator, .{ .operation = .{ .property = .{ .target = port.property, .action = action } }, .diagnostic = denied });
                }
                for (boundary.items[count..]) |pending|
                    try operations.appendSlice(allocator, &try effect_instruction.Instruction.exclusiveLoan(pending.property.region, receipt.property, .lend, denied));
                const inputs = try boundary.toOwnedSlice(allocator);
                errdefer allocator.free(inputs);
                const published = try outputs.toOwnedSlice(allocator);
                errdefer allocator.free(published);
                return publishInstructions(allocator, ports.items, inputs, results, published, paths, sites.keys(), operations.items);
            }
            if (signature.safety_primitive == .relocate) {
                if (input.len != 2 or storage_formals.items.len != 2 or results.len != 0) return error.InvalidInterface;
                for (input) |binding| {
                    const target = value_shape.describe(graph, graph.binding(binding).ty).reference.child;
                    if (value_shape.containsObservation(graph, target) and !value_shape.transport(graph, target).movesOwner()) return error.UnsupportedProjection;
                    try appendValuePorts(graph, allocator, paths.allocator(), binding, target, &next_region, &ports, &boundary, .contents);
                }
                var operations: std.ArrayList(effect_instruction.Instruction) = .empty;
                defer operations.deinit(allocator);
                try transferPlaces(graph, allocator, boundary.items, input[0], input[1], &operations);
                var sites: Sites = .empty;
                defer sites.deinit(allocator);
                for (operations.items) |*op| if (op.diagnostic) |diagnostic| {
                    op.diagnostic = try recordDiagnostic(allocator, &sites, null, @intFromEnum(diagnostic));
                };
                const inputs = try boundary.toOwnedSlice(allocator);
                errdefer allocator.free(inputs);
                return publishInstructions(allocator, ports.items, inputs, results, &.{}, paths, sites.keys(), operations.items);
            }

            const body = signature.body orelse return error.UnsupportedBody;
            const Flow = @import("structured_flow.zig").Flow;
            const flow = try Flow.lowerEffects(allocator, graph, body);
            defer flow.deinit(allocator);
            var body_nodes = try @import("../global/reachability.zig").localBodyNodes(allocator, graph, body);
            defer body_nodes.deinit();
            var traversed: std.AutoHashMapUnmanaged(Graph.GlobalBindingId, void) = .empty;
            defer traversed.deinit(allocator);
            var ingress: ?Graph.GlobalBindingId = null;
            var output_type: ?Graph.GlobalTypeId = null;
            var field_nodes = body_nodes.keyIterator();
            while (field_nodes.next()) |site| {
                const node = graph.node(site.*);
                if (node.content == .pointer_assignment) {
                    const pointer = graph.node(node.content.pointer_assignment.pointer).content;
                    if (pointer == .binding_use) try traversed.put(allocator, pointer.binding_use, {});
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
                        try self.demandForwardedPointees(graph, allocator, call.input, call.callee, input, &traversed);
                }
                if (node.content == .address_of) {
                    const target = graph.node(node.content.address_of).content;
                    if (target == .binding_use) try traversed.put(allocator, target.binding_use, {});
                }
                if (node.content == .virtual_call) {
                    const call = graph.virtual_calls.items[@intFromEnum(node.content.virtual_call)];
                    try self.demandForwardedPointees(graph, allocator, call.input, null, input, &traversed);
                    const handle = graph.node(call.handle).content;
                    const source = if (handle == .address_of) graph.node(handle.address_of).content else handle;
                    if (source == .binding_use) try traversed.put(allocator, source.binding_use, {});
                }
                if (node.content != .struct_field_access and node.content != .dereference) continue;
                const leaf = value_shape.Value.fromType(graph, node.ty orelse continue);
                if (!leaf.observesStorage() and !value_shape.containsObservation(graph, node.ty.?) and !value_shape.containsCustody(graph, node.ty.?)) continue;
                const receiver = graph.node(try peelFields(graph, site.*, null)).content;
                if (receiver != .dereference) continue;
                const pointer = graph.node(receiver.dereference.pointer).content;
                if (pointer == .binding_use) try traversed.put(allocator, pointer.binding_use, {});
            }

            // The typed buffer is an extra symbolic parameter. The native
            // invocation contains no storage rights. Bind those separately
            // and require a handoff even if no payload field is read.
            if (ingress) |binding| {
                const region = std.math.cast(u31, next_region) orelse return error.GraphTooLarge;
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
                const region = std.math.cast(u31, next_region) orelse return error.GraphTooLarge;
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
                if (traversed.contains(binding) and (shape == .reference or shape == .virtual)) {
                    const target = if (shape == .reference) shape.reference.child else ty;
                    const child = value_shape.describe(graph, target);
                    const depth: usize = @intFromBool(shape == .reference);
                    if (child == .virtual) {
                        if (uniqueDescriptor(graph, target)) |descriptor| {
                            const receiver = graph.node(descriptor.value).ty orelse return error.UnsupportedVirtual;
                            const pointer = value_shape.describe(graph, receiver);
                            if (pointer != .reference) return error.UnsupportedVirtual;
                            if (value_shape.describe(graph, pointer.reference.child) == .record)
                                try appendValuePorts(graph, allocator, paths.allocator(), binding, pointer.reference.child, &next_region, &ports, &boundary, .{ .through = depth + 1 });
                        }
                    }
                    if (child == .record or child == .virtual)
                        try appendValuePorts(graph, allocator, paths.allocator(), binding, target, &next_region, &ports, &boundary, .{ .through = depth });
                    if (shape == .virtual) continue;
                }
                if (!owner and shape == .choice and input_transport.observations) {
                    if (input_transport.custody) return error.UnsupportedBody;
                } else if (!owner and shape != .record and shape != .virtual) continue;
                try appendValuePorts(graph, allocator, paths.allocator(), binding, ty, &next_region, &ports, &boundary, .input);
            }

            var edge_arena = std.heap.ArenaAllocator.init(allocator);
            defer edge_arena.deinit();
            const Uses = struct {
                address: enum { none, read, write } = .none,
                field_address: bool = false,
                exposed: std.ArrayList([]const Projection) = .empty,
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
            var receipt_nodes = body_nodes.keyIterator();
            while (receipt_nodes.next()) |site| {
                const node = graph.node(site.*).content;
                if (node != .function_call or node.function_call.callee_value != null) continue;
                const call = node.function_call;
                const callee = graph.function(call.callee);
                const transfer = @import("../primitives/registry.zig").forPrimitive(callee.safety_primitive);
                const demand = transfer.requires_storage_input orelse transfer.consumes_storage_input;
                if (demand == null and callee.safety_primitive != .none and callee.safety_primitive != .execution_lend) continue;
                const arguments = selectedCallArguments(graph, call.input, callee.input) catch continue;
                var path: std.ArrayList(Projection) = .empty;
                defer path.deinit(allocator);
                var publication: ?*const FlowPublication = null;
                arguments_loop: for (arguments, 0..) |argument, index| {
                    // An address created to implement an assignment does
                    // not itself expose a place across a call boundary.
                    const actual = graph.node(argument.value).content;
                    if (actual == .address_of and graph.node(actual.address_of).content == .struct_field_access) {
                        path.clearRetainingCapacity();
                        if (try structuralPlace(graph, allocator, actual.address_of, &.{}, &path)) |root| {
                            if (std.mem.indexOfScalar(Graph.GlobalBindingId, results, root) != null) {
                                const use = try uses.getOrPutValue(allocator, root, .{});
                                const scratch = edge_arena.allocator();
                                try use.value_ptr.exposed.append(scratch, try scratch.dupe(Projection, path.items));
                            }
                        }
                    }
                    if (demand != null and demand.? != index) continue;
                    path.clearRetainingCapacity();
                    const binding = (try structuralPlace(graph, allocator, argument.value, &.{}, &path)) orelse continue;
                    // A borrowed projection does not transfer a linear receipt.
                    for (path.items) |step| {
                        if (step == .dereference) continue :arguments_loop;
                    }
                    if (std.mem.indexOfScalar(Graph.GlobalBindingId, input, binding) == null) continue;
                    if (demand != null) {
                        try appendReceiptPort(.acquisition_receipt, allocator, paths.allocator(), binding, path.items, &next_region, &ports, &boundary);
                        continue;
                    }
                    // Pull only demanded linear leaves through the actual argument.
                    // A plain scalar copy does not itself mint a receipt.
                    const ty = graph.node(argument.value).ty orelse continue;
                    const indirect = value_shape.describe(graph, ty) == .reference;
                    if (indirect and !traversed.contains(binding)) continue;
                    if (publication == null) publication = try self.discoverFlow(call.callee) orelse break;
                    const prefix = path.items.len;
                    for (publication.?.inputs) |formal| {
                        const kind = formal.property.kind;
                        if (kind != (if (indirect) Property.Kind.pending_execution else Property.Kind.acquisition_receipt)) continue;
                        if (!std.mem.eql(u8, graph.text(graph.binding(formal.binding).name), graph.text(argument.name))) continue;
                        path.shrinkRetainingCapacity(prefix);
                        try path.appendSlice(allocator, formal.projections);
                        if (!indirect) {
                            try appendReceiptPort(.acquisition_receipt, allocator, paths.allocator(), binding, path.items, &next_region, &ports, &boundary);
                            continue;
                        }
                        // A pending loan follows the referent, never the slot
                        // holding its address or the receipt owner.
                        if (findValuePort(boundary.items, binding, path.items, kind) != null) continue;
                        const place = findValuePort(boundary.items, binding, path.items, .generation) orelse return error.UnsupportedExecution;
                        const pending: Property = .{ .region = place.property.region, .kind = kind };
                        try ports.append(allocator, pending);
                        try boundary.append(allocator, .{ .binding = binding, .projections = place.projections, .property = pending });
                    }
                }
            }
            const input_count = ports.items.len;
            var locals: std.AutoHashMapUnmanaged(Graph.GlobalBindingId, u32) = .empty;
            defer locals.deinit(allocator);
            var value_ports: std.ArrayList(FlowPublication.Port) = .empty;
            defer value_ports.deinit(allocator);
            // Keep allocated result regions clear of lexical snapshot keys.
            const snapshot_base = next_region;
            next_region += graph.bindings.items.len;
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
            var snapshots: Snapshots = .{};
            defer snapshots.deinit(allocator);
            var node_keys = body_nodes.keyIterator();
            while (node_keys.next()) |site| {
                const node = graph.node(site.*).content;
                const target = switch (node) {
                    .address_of, .move_value => |operand| operand,
                    .assignment => |assignment| {
                        const entry = try uses.getOrPutValue(allocator, assignment.binding, .{});
                        entry.value_ptr.assigned = true;
                        continue;
                    },
                    else => continue,
                };
                const base = try peelFields(graph, target, null);
                const place = graph.node(base).content;
                if (place != .binding_use) continue;
                const entry = try uses.getOrPutValue(allocator, place.binding_use, .{});
                const use = entry.value_ptr;
                if (node == .move_value) {
                    use.moved = true;
                } else if (target != base) {
                    use.field_address = true;
                } else if (use.address != .write) {
                    const pointer = if (graph.node(site.*).ty) |id| graph.resolvedSemanticType(id) else null;
                    use.address = if (pointer != null and pointer.? == .pointer and pointer.?.pointer.mutability == .read_only) .read else .write;
                }
            }
            // The producer can assign into a local declared before a
            // branch. Its outcome and receipt follow the destination slot.
            const first_leaf = value_ports.items.len;
            var acquisitions: std.AutoHashMapUnmanaged(Graph.GlobalBindingId, Acquisition) = .empty;
            defer acquisitions.deinit(allocator);
            for (flow.blocks) |block| {
                const write = block.bindingWrite(graph) orelse continue;
                const binding = write.binding;
                const value = write.value;
                const statement = graph.node(block.action.statement).content;
                // Resolve stable dispatch before sizing the result boundary.
                // Only the descriptor is static. The receiver is read at the call.
                if (statement == .binding_declaration) {
                    const slot = graph.binding(binding);
                    if (@intFromEnum(slot.ty) >= graph.types.items.len) return error.UnsupportedBody;
                    if (!slot.deferred_initialization and value_shape.describe(graph, slot.ty) == .virtual) {
                        const use = uses.get(binding) orelse Uses{};
                        if (slot.mutability != .constant and (use.address == .write or use.mutated())) continue;
                        const expression = graph.node(value).content;
                        if (expression != .virtualize and expression != .binding_use and
                            graph.node(callProjection(graph, value).site).content != .function_call) continue;
                        const region = std.math.cast(u31, snapshot_base + @as(usize, @intFromEnum(binding))) orelse return error.GraphTooLarge;
                        try snapshots.coordinates.put(allocator, binding, .{ .region = region });
                        continue;
                    }
                }
                const producer = nativeAcquisition(graph, value) orelse continue;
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
                try appendReceiptPort(.acquisition_receipt, allocator, paths.allocator(), binding, &.{}, &next_region, &ports, &value_ports);
                const receipt = (findValuePort(value_ports.items, binding, &.{}, .acquisition_receipt) orelse return error.InvalidInterface).property;
                entry.value_ptr.* = .{
                    .outcome = .{ .region = receipt.region, .kind = .local_control },
                    .receipt = receipt,
                    .failure = producer.failure,
                };
            }
            // Discover linear paths before freezing the result boundary. A
            // typed move substitutes a path prefix and preserves the suffix.
            // Every derived path is a subobject of a finite by-value type.
            var routes: std.ArrayList(ValueRoute) = .empty;
            defer routes.deinit(allocator);
            for (flow.blocks) |block| {
                if (block.action == .switch_case) {
                    const selected = block.action.switch_case;
                    const arm = graph.switch_cases.items[@intFromEnum(selected.case)];
                    if (arm.payload_mode != .move) continue;
                    const selection = graph.switches.items[@intFromEnum(selected.selection)];
                    const node = graph.node(selection.expression);
                    if (node.content != .binding_use) continue;
                    const variants = @import("../global/types.zig").variants(graph, node.ty orelse return error.UnsupportedBody) orelse continue;
                    try routes.append(allocator, .{
                        .from = node.content.binding_use,
                        .to = arm.payload_binding orelse continue,
                        .source = try paths.allocator().dupe(Projection, &.{.{ .variant = @intFromEnum(arm.variant) - variants.start }}),
                    });
                    continue;
                }
                const write = block.bindingWrite(graph) orelse continue;
                const binding = write.binding;
                const value = write.value;
                if (!value_shape.transport(graph, graph.binding(binding).ty).movesOwner()) continue;
                var path: std.ArrayList(Projection) = .empty;
                defer path.deinit(allocator);
                try discoverValueRoutes(graph, allocator, paths.allocator(), value, binding, &path, &routes);
                try self.appendCallReceiptPorts(&snapshots, paths.allocator(), value, binding, &next_region, &ports, &value_ports);
            }
            // Appended ports form the worklist. Copy the port before growing
            // the list, as only the projection slices have stable addresses.
            var route_path: std.ArrayList(Projection) = .empty;
            defer route_path.deinit(allocator);
            var cursor: usize = 0;
            while (cursor < input_count + value_ports.items.len) : (cursor += 1) {
                const leaf = if (cursor < input_count) boundary.items[cursor] else value_ports.items[cursor - input_count];
                if (leaf.property.kind != .acquisition_receipt) continue;
                for (routes.items) |route| {
                    if (route.from != leaf.binding) continue;
                    const n = route.source.len;
                    if (leaf.projections.len < n or !FlowPublication.sameProjectionPath(leaf.projections[0..n], route.source)) continue;
                    route_path.clearRetainingCapacity();
                    try route_path.appendSlice(allocator, route.destination);
                    try route_path.appendSlice(allocator, leaf.projections[n..]);
                    try appendReceiptPort(.acquisition_receipt, allocator, paths.allocator(), route.to, route_path.items, &next_region, &ports, &value_ports);
                }
            }
            // Only result paths belong to the public prefix. Local receipt
            // coordinates follow private storage and are projected at exit.
            var value_end = input_count + first_leaf;
            for (value_ports.items[first_leaf..], first_leaf..) |leaf, index| {
                if (std.mem.indexOfScalar(Graph.GlobalBindingId, results, leaf.binding) == null) continue;
                std.mem.swap(FlowPublication.Port, &value_ports.items[value_end - input_count], &value_ports.items[index]);
                std.mem.swap(Property, &ports.items[value_end], &ports.items[input_count + index]);
                value_end += 1;
            }
            const local_receipts = ports.items.len - value_end;
            // One private backing coordinate per establishment site, distinct
            // from the slot containing the copyable address. A repeat must
            // prove vacancy before it can renew this coordinate.
            var staging: ?u32 = null;
            var storage_sites = body_nodes.keyIterator();
            while (storage_sites.next()) |site| {
                const target_fn = try self.discoverTarget(&snapshots, site.*) orelse continue;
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
                    for (callee.outputs) |output| {
                        if (output.property.kind != .acquisition_origin) continue;
                        if (std.mem.indexOfScalar(Graph.GlobalBindingId, callee.results, output.binding) == null)
                            staging = Property.lexicalRegion(std.math.cast(u31, graph.bindings.items.len + graph.nodes.items.len) orelse return error.GraphTooLarge);
                        break;
                    } else continue;
                }
                const region = try privateBacking(graph, site.*);
                try appendBacking(allocator, &ports, region);
            }
            if (staging) |region| try appendBacking(allocator, &ports, region);

            const backing_end = ports.items.len - local_receipts;
            if (local_receipts != 0) std.mem.rotate(Property, ports.items[value_end..], local_receipts);
            // A by-value parameter starts in an initialized local slot.
            // Materialize it only when its occupancy can change.
            for (input) |binding| {
                const use = uses.get(binding) orelse continue;
                if (!use.mutated() or locals.contains(binding)) continue;
                const ty = graph.binding(binding).ty;
                if (value_shape.describe(graph, ty) != .scalar or valueFact(graph, ty) != .initialization) continue;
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
                try appendStoragePorts(allocator, &ports, region);
                try ports.append(allocator, .{ .region = region, .kind = .reference_origin });
            }

            var producers = acquisitions.valueIterator();
            while (producers.next()) |producer| try ports.append(allocator, producer.outcome);
            var captured_results: std.AutoHashMapUnmanaged(Site, u32) = .empty;
            defer captured_results.deinit(allocator);
            for (flow.blocks) |block| {
                const capture: ?struct { site: Site, kind: ValueFact } = switch (block.action) {
                    .choice_value => |expression| .{ .site = expression, .kind = .choice_tag },
                    .condition => |condition| .{ .site = condition.expression, .kind = .boolean },
                    else => null,
                };
                if (capture) |target| capture_result: {
                    const ty = graph.node(target.site).ty orelse break :capture_result;
                    if (valueFact(graph, ty) != target.kind or captured_results.contains(target.site) or
                        graph.node(callProjection(graph, target.site).site).content != .function_call) break :capture_result;
                    const region = std.math.cast(u32, graph.bindings.items.len + @as(usize, @intFromEnum(target.site))) orelse return error.GraphTooLarge;
                    try captured_results.put(allocator, target.site, @intCast(ports.items.len));
                    try ports.append(allocator, .{ .region = region, .kind = .local_control });
                }
                if (block.action == .switch_case) {
                    const arm = graph.switch_cases.items[@intFromEnum(block.action.switch_case.case)];
                    if (arm.payload_binding) |binding| {
                        const ty = graph.binding(binding).ty;
                        if ((arm.payload_mode == .value or arm.payload_mode == .move) and !locals.contains(binding)) {
                            const payload_transport = value_shape.transport(graph, ty);
                            if (payload_transport.copiesObservations() or (arm.payload_mode == .move and payload_transport.movesOwner())) {
                                try locals.put(allocator, binding, @intCast(ports.items.len));
                                try appendValuePorts(graph, allocator, paths.allocator(), binding, ty, &next_region, &ports, &value_ports, .{ .local = .stable });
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
                        try snapshots.coordinates.put(allocator, local, .{ .region = region });
                        try appendStoragePorts(allocator, &ports, region);
                        try ports.append(allocator, .{ .region = region, .kind = .reference_origin });
                        if (borrowed_record or addressed_handle) {
                            if (binding.deferred_initialization or binding.initialization == null) return error.UnsupportedBody;
                            try appendValuePorts(graph, allocator, paths.allocator(), local, binding.ty, &next_region, &ports, &value_ports, .{ .local = .stable });
                        }
                    }
                    continue;
                }
                const initializer = if (block.bindingWrite(graph)) |write| write.value else null;
                if (snapshots.coordinates.get(node.binding_declaration)) |slot| {
                    const region = slot.region;
                    if (value_shape.describe(graph, binding.ty) == .virtual) {
                        try locals.put(allocator, node.binding_declaration, @intCast(ports.items.len));
                        for (referencePorts(region)) |property| {
                            try ports.append(allocator, property);
                            try value_ports.append(allocator, .{ .binding = node.binding_declaration, .property = property });
                        }
                        continue;
                    }
                }
                // A reference slot with no writes or address uses retains
                // its declaration-time observation even if declared mutable.
                const stable_slot = binding.mutability == .constant or
                    use.stable();
                const captures_copy = stable_slot and
                    (if (initializer) |value| referenceCopyBinding(graph, value) != null else false);
                const owner = binding_transport.movesOwner();
                // Structural ports describe the stored value regardless of
                // which expression produces it. Stable reference aliases use
                // the snapshot path below unless the call returns a new origin.
                const tracks_initializer = owner or borrowed_record or (shape == .choice and binding_transport.copiesObservations()) or if (initializer) |value| tracked: {
                    if (captures_copy or !binding_transport.copiesObservations()) break :tracked false;
                    const call = graph.node(callProjection(graph, value).site).content;
                    break :tracked call == .function_call or call == .virtual_call or call == .move_value;
                } else false;
                if (!binding.deferred_initialization and tracks_initializer) {
                    if (!locals.contains(node.binding_declaration)) {
                        try locals.put(allocator, node.binding_declaration, @intCast(ports.items.len));
                        const private_moves = borrowed_record and use.moved and !use.assigned and !use.field_address;
                        try appendValuePorts(graph, allocator, paths.allocator(), node.binding_declaration, binding.ty, &next_region, &ports, &value_ports, .{ .local = if (private_moves) .movable else .stable });
                    }
                    continue;
                }
                if (value_shape.describe(graph, binding.ty) == .reference and
                    stable_slot and !binding.deferred_initialization and binding.initialization != null)
                {
                    const local = node.binding_declaration;
                    if (!snapshots.coordinates.contains(local)) {
                        const region = std.math.cast(u31, snapshot_base + @as(usize, @intFromEnum(local))) orelse return error.GraphTooLarge;
                        try snapshots.coordinates.put(allocator, local, .{ .region = region });
                    }
                }
                const kind = valueFact(graph, binding.ty) orelse continue;
                if ((binding.deferred_initialization or binding.initialization == null) and !acquisitions.contains(node.binding_declaration)) continue;
                if (kind == .boolean and binding.mutability == .constant) {
                    const value = graph.node(initializer.?).content;
                    const candidate = if (value == .struct_field_access) graph.node(value.struct_field_access.value).content else value;
                    if (candidate != .function_call) continue;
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
                try value_shape.walk(graph, ty, allocator, ResultLayout{
                    .allocator = allocator,
                    .paths = edge_arena.allocator(),
                    .binding = result,
                    .exposed = use.exposed.items,
                    .base = @as(usize, graph.bindings.items.len) + graph.nodes.items.len + 2,
                    .start = place_start,
                    .ports = &ports,
                    .values = &value_ports,
                });
            }
            const result_places = value_ports.items[place_start..];
            snapshots.aggregate_ports = value_ports.items;
            // Blocks need not follow definition order. Link copies to their
            // immediate producers and share the root place of each chain
            // before resolving any borrow through those copies.
            var copies: std.ArrayList(*Snapshots.Slot) = .empty;
            defer copies.deinit(allocator);
            var slots = snapshots.coordinates.iterator();
            while (slots.next()) |entry| {
                const local = entry.key_ptr.*;
                const slot = entry.value_ptr;
                if (Property.isLexicalRegion(slot.region) or value_shape.describe(graph, graph.binding(local).ty) != .reference) continue;
                var origin = slot;
                var binding = local;
                while (origin.selection == null and origin.copy_from == null) {
                    const value = graph.binding(binding).initialization orelse break;
                    if (graph.node(value).content == .address_of) {
                        var reverse: std.ArrayList(Projection) = .empty;
                        defer reverse.deinit(allocator);
                        const base = try borrowRoot(graph, value, null, .{ .allocator = allocator, .reverse = &reverse });
                        const selection = try paths.allocator().create(Snapshots.Selection);
                        selection.* = .{
                            .base = base,
                            .reverse = try paths.allocator().dupe(Projection, reverse.items),
                            .source = null,
                        };
                        if (base == value) {
                            const root = try peelFields(graph, graph.node(value).content.address_of, null);
                            const place = graph.node(root).content;
                            if (place != .binding_use) break;
                            const region = ownerRegion(&.{}, value_ports.items, place.binding_use) orelse break;
                            if (!Property.isLexicalRegion(region)) break;
                            selection.source = .{ .region = region, .observation = .{ .region = region, .kind = .generation } };
                            selection.resolveOwner(value_ports.items);
                        }
                        origin.selection = selection;
                        break;
                    }
                    binding = referenceCopyBinding(graph, value) orelse relocation.forwardedBinding(graph, value) catch break;
                    // Formal referents already have a place in the function
                    // interface. Preserve that path for projected custody checks.
                    if (findValuePort(boundary.items, binding, &.{}, .generation)) |_| {
                        const selection = try paths.allocator().create(Snapshots.Selection);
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
                    origin.copy_from = source.region;
                    try copies.append(allocator, origin);
                    origin = source;
                }
                while (copies.pop()) |copy| copy.selection = origin.selection;
                try ports.appendSlice(allocator, &referencePorts(slot.region));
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
                if (selection.owner != null) try ports.append(allocator, fieldVersion(slot.region));
            }

            for ([_][]const FlowPublication.Port{ boundary.items, value_ports.items }) |layout| {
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
                try appendStoragePorts(allocator, &ports, try lexicalOwner(formal.binding));
            }
            for (flow.blocks) |block| {
                if (block.action == .destination and block.action.destination.phase == .capture) {
                    const write = block.action.destination.write;
                    if (Flow.Block.selectedBinding(graph, write) != null)
                        try ports.append(allocator, try capturedGeneration(graph, write));
                }
                if (block.action != .statement) continue;
                // Boundary discovery must not reject an unreachable call.
                const cleanup = (cleanupAt(graph, &snapshots, block.action.statement) catch continue) orelse continue;
                const binding = cleanup.binding;
                if (!cleanup.through and ownerRegion(boundary.items, value_ports.items, binding) == null) continue;
                if (field_receiver == null and (cleanup.through or block.cleanup == .field or graph.node(block.action.statement).content == .function_call)) {
                    // A consumed child needs a receiver distinct from its live parent.
                    field_receiver = Property.lexicalRegion(std.math.cast(u31, graph.bindings.items.len + graph.nodes.items.len + 1) orelse return error.GraphTooLarge);
                    try appendStoragePorts(allocator, &ports, field_receiver.?);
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
            const edges = try allocator.alloc([]const EffectSummary.FlowEdge, flow.blocks.len + 1 + @as(usize, @intFromBool(output_slot != null or result_places.len != 0)));
            defer allocator.free(edges);
            var sites: Sites = .empty;
            defer sites.deinit(allocator);
            var identity = try EffectSummary.publishIdentity(allocator, ports.items);
            defer identity.deinit(allocator);
            defer identity.releaseInstructionIndex();
            @memset(edges, &.{});
            var seen = try std.DynamicBitSetUnmanaged.initEmpty(allocator, flow.blocks.len);
            defer seen.deinit(allocator);
            var pending: std.ArrayList(usize) = .empty;
            defer pending.deinit(allocator);
            try pending.append(allocator, flow.entry);
            while (pending.pop()) |index| {
                if (seen.isSet(index)) continue;
                seen.set(index);
                const block = flow.blocks[index];
                const row = &rows[index];
                const out = &edges[index];
                if (index == flow.return_exit) {
                    const edge = try edge_arena.allocator().create(EffectSummary.FlowEdge);
                    edge.* = .{ .target = flow.normal_exit, .effect = &identity };
                    out.* = (&edge.*)[0..1];
                    continue;
                }
                var buffer: [2]Flow.Edge = undefined;
                const successors = flow.edges(index, &buffer);
                for (successors) |edge| {
                    const statement_site = if (block.action == .statement) block.action.statement else null;
                    errdefer if (self.failure == null) {
                        const site = switch (block.action) {
                            .destination => |access| access.write,
                            .statement, .evaluate => |statement| statement,
                            .condition => |condition| condition.expression,
                            .choice_value, .propagate => |site| site,
                            .switch_case => |case| graph.switches.items[@intFromEnum(case.selection)].expression,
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
                            try appendInstructions(allocator, edge_arena.allocator(), &identity, operations.items, edge.destination, &row.transitions);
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
                            if (parent.originProperty() != null) return error.UnsupportedReplacement;
                            try requireObservationAccess(allocator, parent, write_site, .{ .value = true }, &sites, &operations);
                            try checkSelection(allocator, slot, write_site, &sites, &operations);
                        }
                        if (block.operand == .replacement) {
                            const prepared = block.operand.replacement;
                            const place = try Place.moved(graph, &snapshots, prepared);
                            const source = ownerPorts(try place.take(allocator, graph, boundary.items, value_ports.items, prepared, &sites, &operations));
                            const destination = for (boundary.items) |port| {
                                if (port.property.kind == .value_generation and port.property.region == field) break port;
                            } else return error.UnsupportedReplacement;
                            try operations.append(allocator, .{ .operation = .{ .access_observation = .{
                                .origin = .{ .region = slot.region, .kind = .reference_origin },
                                .use = .{ .initialize = .{
                                    .source = source[0],
                                    .occupied = try recordDiagnostic(allocator, &sites, write_site, DiagnosticSite.cleanup_retirement_step),
                                    .empty_source = try recordDiagnostic(allocator, &sites, prepared, DiagnosticSite.move_occupancy_step),
                                } },
                            } } });
                            try moveContents(allocator, value_ports.items, place.binding, boundary.items, destination.binding, destination.projections, .{
                                .source = try recordDiagnostic(allocator, &sites, prepared, DiagnosticSite.move_occupancy_step),
                                .destination = try recordDiagnostic(allocator, &sites, write_site, DiagnosticSite.cleanup_retirement_step),
                            }, &operations);
                            try vacate(allocator, &operations, source[1]);
                            if (self.annotations) |annotations| try annotations.recordInitialization(allocator, write_site, true);
                        }
                        try appendInstructions(allocator, edge_arena.allocator(), &identity, operations.items, edge.destination, &row.transitions);
                        continue;
                    }
                    const write: ?ValueWrite = switch (block.action) {
                        .statement => try valueWrite(allocator, graph, block, &locals, ports.items, value_ports.items),
                        .choice_value => |expression| captureWrite(&captured_results, expression, .choice_tag),
                        .condition => |condition| captureWrite(&captured_results, condition.expression, .boolean),
                        else => null,
                    };
                    const destruction = if (statement_site) |site| try cleanupAt(graph, &snapshots, site) else null;
                    const evaluated_site = if (block.action == .evaluate) block.action.evaluate else if (destruction == null) statement_site else null;
                    if (if (write) |update| update.operand else evaluated_site) |site| {
                        const result = if (write != null and write.?.kind == .reference and write.?.field == null)
                            try ValueSource.callDestination(graph, edge_arena.allocator(), site)
                        else
                            ValueSource{ .site = site, .path = &.{} };
                        const projection: CallProjection = if (write != null or block.action == .evaluate) callProjection(graph, result.site) else .{ .site = site, .index = 0 };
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
                                    for (arguments) |argument|
                                        try self.lowerArgument(allocator, graph, argument.value, input, boundary.items, &snapshots, &locals, ports.items, &sites, &operations);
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
                                    try appendInstructions(allocator, edge_arena.allocator(), &identity, operations.items, edge.destination, &row.transitions);
                                }
                                continue;
                            }
                        };
                        const call_node = graph.node(call_site).content;
                        const resolved = try self.resolveCall(graph, call_site, boundary.items, &snapshots, allocator);
                        if (resolved == null and call_node == .virtual_call) {
                            const dispatch = graph.virtual_calls.items[@intFromEnum(call_node.virtual_call)];
                            const handle = graph.node(dispatch.handle).content;
                            const parameters = try self.requireErasedAccess(dispatch);
                            const arguments = try selectedCallArguments(graph, dispatch.input, parameters);
                            var reads: std.ArrayList(effect_instruction.Instruction) = .empty;
                            defer reads.deinit(allocator);
                            for (arguments, 0..) |argument, ordinal| {
                                const ty = graph.fields.items[parameters.start + ordinal].ty;
                                if (ordinal == dispatch.self_input_index) {
                                    // Loading a handle reads its slot. Only the captured
                                    // receiver needs the method's access permission.
                                    if (handle == .address_of)
                                        try accessValue(allocator, graph, boundary.items, &snapshots, handle.address_of, .read, &sites, &reads)
                                    else
                                        try requireStorageAccess(allocator, graph, boundary.items, &snapshots, dispatch.handle, call_site, .read, &sites, &reads);
                                    const receiver = try resolveReference(graph, allocator, boundary.items, &snapshots, dispatch.handle, &.{.dereference});
                                    try requireObservationAccess(allocator, receiver, call_site, .{ .value = dispatch.self_permission == .read_write }, &sites, &reads);
                                } else if (value_shape.describe(graph, ty) == .reference) {
                                    const permission = value_shape.describe(graph, ty).reference.mutability;
                                    try requireStorageAccess(allocator, graph, boundary.items, &snapshots, argument.value, call_site, if (permission == .read_write) .write else .read, &sites, &reads);
                                } else if (value_shape.Value.fromType(graph, ty).carries_address) {
                                    if (write != null) return error.UnsupportedVirtual;
                                    try requireAddressUse(allocator, graph, boundary.items, &snapshots, argument.value, &sites, &reads);
                                } else {
                                    try self.lowerArgument(allocator, graph, argument.value, input, boundary.items, &snapshots, &locals, ports.items, &sites, &reads);
                                }
                            }
                            if (write) |update| {
                                const target = ports.items[update.target];
                                if (update.kind != .initialization or target.kind != .local_control or result_index != 0) return error.UnsupportedVirtual;
                                try reads.append(allocator, booleanWrite(target, true));
                            }
                            try appendInstructions(allocator, edge_arena.allocator(), &identity, reads.items, edge.destination, &row.transitions);
                            continue;
                        }
                        if (resolved) |invocation| {
                            const callee = try self.inferFlow(invocation.callee);
                            if (callee.worker != null) return error.UnsupportedExecution;
                            const arguments = try selectedCallArguments(graph, invocation.input, graph.function(invocation.callee).input);
                            var reads: std.ArrayList(effect_instruction.Instruction) = .empty;
                            defer reads.deinit(allocator);
                            var borrowed: std.AutoArrayHashMapUnmanaged(u32, BorrowedPlace) = .empty;
                            defer borrowed.deinit(allocator);
                            var close_borrows: std.ArrayList(effect_instruction.Instruction) = .empty;
                            defer close_borrows.deinit(allocator);
                            if (invocation.capture) |capture| {
                                if (capture.slot) |slot| try requireStorageAccess(allocator, graph, boundary.items, &snapshots, slot, call_site, .read, &sites, &reads);
                                try requireLiveObservation(allocator, capture.reference, call_site, &sites, &reads);
                            }
                            for (arguments, 0..) |argument, argument_index| {
                                if (invocation.capture) |capture| {
                                    if (argument_index == capture.position) continue;
                                }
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
                                    if (try projectedPlace(graph, allocator, &snapshots, operand.content.address_of) != null) continue;
                                    const base = try borrowFootprint(graph, argument.value, pointer.reference.mutability);
                                    if (base == argument.value or !try callee.permitsEnclosingFootprint(allocator, graph, argument.name)) return error.UnsupportedBody;
                                    try requireStorageAccess(allocator, graph, boundary.items, &snapshots, base, operand.content.address_of, if (pointer.reference.mutability == .read_write) .write else .read, &sites, &reads);
                                    continue;
                                }
                                if (ownerBorrow(graph, &snapshots, boundary.items, argument.value)) |borrow| {
                                    const shape = value_shape.describe(graph, operand.ty orelse return error.UnsupportedBody);
                                    if (shape != .reference) return error.UnsupportedBody;
                                    const owner_binding: Graph.GlobalBindingId = @enumFromInt(Property.lexicalOrdinal(borrow.region));
                                    const owner = ownerRegion(boundary.items, value_ports.items, owner_binding) orelse return error.InvalidInterface;
                                    for (arguments) |other| {
                                        const actual = graph.node(other.value).content;
                                        if (actual == .move_value and (try Place.moved(graph, &snapshots, other.value)).binding == owner_binding) return error.UnsupportedBody;
                                    }
                                    if (borrow.region != owner) try requireOwner(allocator, graph, boundary.items, value_ports.items, owner_binding, owner, &.{}, argument.value, .read, &sites, &reads);
                                    if (borrow.region == owner) {
                                        if (borrow.observation.kind == .generation_snapshot)
                                            try requireLiveObservation(allocator, borrow, argument.value, &sites, &reads);
                                        const slot = try borrowed.getOrPut(allocator, owner);
                                        const writable = shape.reference.mutability == .read_write;
                                        // Custody is accounted for once per place. Each
                                        // formal retains its own access restriction.
                                        if (slot.found_existing) {
                                            slot.value_ptr.writable = slot.value_ptr.writable or writable;
                                        } else slot.value_ptr.* = .{ .binding = owner_binding, .writable = writable };
                                        continue;
                                    }
                                    // Materialize the whole slot for the duration of this call.
                                    // Stored references retain their own generations beyond it.
                                    try reads.appendSlice(allocator, &startLexicalStorage(borrow.region, true));
                                    try reads.append(allocator, booleanWrite(.{ .region = borrow.region, .kind = .occupancy }, true));
                                    try close_borrows.append(allocator, .{ .operation = .{ .end_storage_lifetime = .{ .region = borrow.region, .cause = .scope } } });
                                    continue;
                                }
                                if (operand.content == .move_value and value_shape.transport(graph, operand.ty orelse return error.UnsupportedBody).movesOwner()) {
                                    const place = try Place.moved(graph, &snapshots, argument.value);
                                    const region = try place.take(allocator, graph, boundary.items, value_ports.items, argument.value, &sites, &reads);
                                    // The callee receives the value, not its former storage.
                                    if (Property.isLexicalRegion(region))
                                        try reads.append(allocator, semantics.retireObservation(region));
                                } else {
                                    try self.lowerArgument(allocator, graph, argument.value, input, boundary.items, &snapshots, &locals, ports.items, &sites, &reads);
                                }
                            }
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
                            if (graph.function(invocation.callee).safety_primitive == .execution_lend) {
                                if (arguments.len != 2) return error.InvalidInterface;
                                worker_id = try workerTarget(graph, arguments[1].value);
                                const worker = try self.inferFlow(worker_id.?);
                                if (try self.checkWorker(callee, worker, .{
                                    .operations = &requirements,
                                    .diagnostics = .{ .sites = &sites, .source_sites = worker.diagnostic_sites, .call = call_site },
                                }) != null) return error.UnsupportedExecution;
                            }
                            var alternatives = callee.effects.effects.items;
                            var contracted: std.ArrayList(EffectSummary) = .empty;
                            defer {
                                for (contracted.items) |*effect| effect.deinit(allocator);
                                contracted.deinit(allocator);
                            }
                            if (call_node == .virtual_call) {
                                const dispatch = graph.virtual_calls.items[@intFromEnum(call_node.virtual_call)];
                                const method = graph.virtual_registries.items[@intFromEnum(dispatch.safety_methods)];
                                const contract = method.safety_contract orelse return error.UnsupportedVirtual;
                                const bindings = graph.function(invocation.callee).input_bindings;
                                var updates: std.ArrayList(effect_instruction.Instruction) = .empty;
                                defer updates.deinit(allocator);
                                // Validate every argument at entry, before an alias can
                                // expire it. Publish the contract on normal exits only.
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
                                    for (alternatives) |*effect| contracted.appendAssumeCapacity(try effect.thenAccessInstructions(allocator, updates.items));
                                    alternatives = contracted.items;
                                }
                            }
                            const formal_inputs = callee.inputs;
                            const mapping = try allocator.alloc(u32, formal_inputs.len + callee.outputs.len);
                            defer allocator.free(mapping);
                            var selected_origins: std.ArrayList(?Property) = .empty;
                            defer selected_origins.deinit(allocator);
                            for (formal_inputs, mapping[0..formal_inputs.len], 0..) |formal, *slot, port_index| {
                                const formal_name = graph.binding(formal.binding).name;
                                var selection = formal;
                                const argument = argument: {
                                    if (invocation.capture) |capture| {
                                        const field = graph.fields.items[graph.function(invocation.callee).input.start + capture.position];
                                        if (std.mem.eql(u8, graph.text(formal_name), graph.text(field.name))) {
                                            if (formal.projections.len != 0) {
                                                const handle = capture.slot orelse break :argument capture.place orelse return error.UnsupportedVirtual;
                                                const path = try edge_arena.allocator().alloc(Projection, formal.projections.len + 1);
                                                path[0] = .dereference;
                                                @memcpy(path[1..], formal.projections);
                                                selection.projections = path;
                                                break :argument handle;
                                            }
                                            slot.* = try bindReference(graph, allocator, ports.items, callee, port_index, capture.reference, &selected_origins);
                                            continue;
                                        }
                                    }
                                    break :argument try namedArgument(graph, arguments, formal_name);
                                };
                                errdefer if (self.failure == null) {
                                    self.failure = .{ .function = function, .site = argument };
                                };
                                if (formal.property.kind == .control) {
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
                                    const tag = try ValueSource.tag(graph, allocator, boundary.items, &snapshots, argument, formal.projections);
                                    slot.* = switch (tag) {
                                        .literal => |active| EffectSummary.literalControlBinding(active),
                                        .port => |property| try propertyCoordinate(ports.items, property),
                                    };
                                    continue;
                                }
                                const argument_node = graph.node(argument).content;
                                if (formal.projections.len != 0 and formal.projections[0] == .variant and argument_node == .choice_literal and
                                    formal.projections[0].variant != try literalVariant(graph, argument))
                                {
                                    slot.* = EffectSummary.absent_input;
                                    continue;
                                }
                                const kind = formal.property.kind;
                                if (kind == .value_custody or kind == .value_generation or kind == .value_occupied or kind.isReceipt()) {
                                    const indirect = formal.projections.len != 0 and formal.projections[0] == .dereference;
                                    if (!kind.isReceipt() and !indirect and argument_node != .move_value) return error.UnsupportedBody;
                                    const source: ValueSource = .{ .site = argument, .path = formal.projections };
                                    const actual = try source.property(allocator, graph, boundary.items, &snapshots, kind);
                                    slot.* = try propertyCoordinate(ports.items, actual);
                                    if (!kind.isReceipt() and std.mem.indexOfScalar(u32, mapping[0..port_index], slot.*) != null)
                                        return error.UnsupportedBody;
                                    continue;
                                }
                                if (formal.property.kind != .control) {
                                    const operand = try self.forwardedObservationOperand(argument);
                                    const borrow = ownerBorrow(graph, &snapshots, boundary.items, argument);
                                    const reference = try resolveArgumentReference(graph, allocator, boundary.items, &snapshots, operand, selection, borrow);
                                    if (formal.property.kind == .generation and try isAddressPort(graph, formal) and hasBackingPort(formal_inputs, formal.property.region))
                                        try validateBacking(snapshots.checked_inputs.items, allocator, allocator, reference, call_site, &sites, &reads);
                                    slot.* = try bindReference(graph, allocator, ports.items, callee, port_index, reference, &selected_origins);
                                    continue;
                                }
                                const ordinal = control: {
                                    switch (try relocation.resolveControl(graph, input, argument)) {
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
                            for (callee.outputs, mapping[formal_inputs.len..]) |formal, *slot| {
                                // Backing is a call output even when its owner
                                // travels through a modified argument.
                                if (Property.isLexicalRegion(formal.property.region)) {
                                    if (formal.binding != selected_result and std.mem.indexOfScalar(Graph.GlobalBindingId, callee.results, formal.binding) != null)
                                        return error.UnsupportedBody;
                                    const region = try privateBacking(graph, call_site);
                                    slot.* = for (ports.items[value_end..backing_end], value_end..) |candidate, coordinate| {
                                        if (candidate.region == region and candidate.kind == formal.property.kind) break @intCast(coordinate);
                                    } else return error.InvalidInterface;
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
                                        const destination = update.binding orelse return error.UnsupportedBody;
                                        const result_type = if (result.path.len == 0) graph.binding(destination).ty else graph.node(result.site).ty orelse return error.UnsupportedBody;
                                        if (!@import("../global/types.zig").equal(graph, result_type, graph.binding(formal.binding).ty))
                                            return error.UnsupportedBody;
                                        const property = for (value_ports.items) |actual| {
                                            if (actual.binding == destination and actual.property.kind.valueKind() == formal.property.kind.valueKind() and
                                                result.matches(actual.projections, formal.projections))
                                                break actual.property;
                                        } else return error.UnsupportedBody;
                                        for (ports.items, 0..) |candidate, coordinate| {
                                            if (std.meta.eql(property, candidate)) break :blk @intCast(coordinate);
                                        }
                                        return error.UnsupportedBody;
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
                                    try commitPlaces(allocator, result_places, binding, update.field orelse &.{}, statement, &sites, &close_borrows);
                                if (update.kind == .reference and declaration == .binding_declaration) {
                                    for (value_ports.items) |leaf| {
                                        if (leaf.binding == declaration.binding_declaration and leaf.property.kind == .value_occupied)
                                            try close_borrows.append(allocator, booleanWrite(leaf.property, true));
                                    }
                                }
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
                            const result_vacancy = for (callee.outputs) |port| {
                                if (port.property.kind.requiresVacantResult())
                                    break try recordDiagnostic(allocator, &sites, call_site, DiagnosticSite.result_vacancy_step);
                            } else null;
                            if (block.action == .condition) {
                                storage_start[0] = guardInstruction(ports.items[write.?.target], edge.outcome == .matched);
                                continuation = storage_start[0..1];
                            }
                            if (result.path.len != 0) {
                                // Only normal returns finish the surrounding constructor.
                                // The call has already populated the selected subtree.
                                try self.transferValue(allocator, graph, boundary.items, &snapshots, write.?.binding orelse return error.InvalidInterface, site, .{ .destination = result.path }, &sites, &close_borrows);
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
                            try bindPlaces(allocator, graph, &borrowed, ports.items, mapping[0..formal_inputs.len], alternatives, value_ports.items);
                            const arena = edge_arena.allocator();
                            const call_transition: EffectSummary.CallTransition = .{
                                .worker = worker_id,
                                .staging = staging,
                                .coordinates = try arena.dupe(u32, mapping),
                                .origins = try arena.dupe(?Property, selected_origins.items),
                                .arguments = try arena.dupe(effect_instruction.Instruction, reads.items),
                                .continuation = try arena.dupe(effect_instruction.Instruction, continuation),
                                .result_vacancy = result_vacancy,
                                .input_count = formal_inputs.len,
                            };
                            for (alternatives) |*alternative| {
                                if (selected_origins.items.len != 0 and alternative.has_normal_exit) {
                                    for (formal_inputs, 0..) |formal, port| {
                                        if (alternative.exitPreservesEntry(port)) continue;
                                        // The graph validates symbolic writes after binding.
                                        // Only renewal requires additional type information.
                                        if (formal.property.kind == .generation_snapshot and !formal.stored_observation) {
                                            for (formal_inputs, 0..) |current, generation| {
                                                if (current.property.kind == .generation and current.property.region == formal.property.region and
                                                    (selected_origins.items[generation] == null or alternative.exitRenewsObservation(generation, port))) break;
                                            } else return error.UnsupportedBody;
                                            continue;
                                        }
                                        if (formal.property.kind != .generation or selected_origins.items[port] == null or alternative.reflectsWrites(port)) continue;
                                        if (!alternative.supportsSelectedInput(port)) return error.UnsupportedBody;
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
                                        if (pointer != .pointer or !value_shape.isPlainValue(graph, pointer.pointer.child)) return error.UnsupportedBody;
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
                                    .target = edge.destination,
                                });
                            }
                            continue;
                        }
                    }
                    if (statement_site) |statement| {
                        const node = graph.node(statement).content;
                        if (destruction) |plan| {
                            var cleanup = plan;
                            const explicit = node == .function_call;
                            if (cleanup.allow_untracked_complete) return error.UnsupportedCleanup;
                            const binding = cleanup.binding;
                            const arena = edge_arena.allocator();
                            const through = cleanup.through;
                            if (through and !explicit) return error.UnsupportedCleanup;
                            var activation_ops: std.ArrayList(effect_instruction.Instruction) = .empty;
                            defer activation_ops.deinit(allocator);
                            var path: std.ArrayList(Projection) = .empty;
                            var owner: ?[2]Property = if (through) null else ownerPorts(ownerRegion(boundary.items, value_ports.items, binding) orelse return error.UnsupportedCleanup);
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
                                    try row.transitions.ensureUnusedCapacity(allocator, 1);
                                    row.transitions.appendAssumeCapacity(.{
                                        .effect = try publishGuard(allocator, &identity, tag.property, edge.outcome == .matched),
                                        .target = edge.destination,
                                    });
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
                            var retiring_slot: ?Snapshots.Slot = null;
                            if (explicit) {
                                const arguments = try selectedCallArguments(graph, cleanup.input.?, graph.function(cleanup.deinit_fn.?).input);
                                const operand = arguments[0].value;
                                const place = try StorageOperand.selected(graph, &snapshots, operand, .{ .allocator = arena, .reverse = &path });
                                const base = if (through) blk: {
                                    if (place != .indirect) return error.UnsupportedCleanup;
                                    try path.append(arena, .dereference);
                                    const parent = if (snapshots.atOperand(graph, operand)) |slot| observed: {
                                        try checkSelection(allocator, slot, statement, &sites, &activation_ops);
                                        retiring_slot = slot;
                                        break :observed try slot.observed();
                                    } else try resolveReference(graph, allocator, boundary.items, &snapshots, place.indirect, &.{});
                                    if (parent.originProperty() != null) return error.UnsupportedCleanup;
                                    try requireObservationAccess(allocator, parent, statement, .{ .value = true }, &sites, &activation_ops);
                                    if (path.items.len == 1) {
                                        owner = storageOwnerPorts(parent.region);
                                        try requireCustody(allocator, null, owner.?[0], true, statement, DiagnosticSite.destroy_occupancy_step, &sites, &activation_ops);
                                    }
                                    break :blk place.indirect;
                                } else if (place == .direct) place.direct else return error.UnsupportedCleanup;
                                if (try relocation.forwardedBinding(graph, base) != binding) return error.UnsupportedCleanup;
                                std.mem.reverse(Projection, path.items);
                                if (through) try requireIntact(.value, allocator, graph, boundary.items, snapshots.atOperand(graph, operand), binding, path.items[1..], statement, DiagnosticSite.destroy_occupancy_step, &sites, &activation_ops);
                                if (self.annotations) |annotations| {
                                    try annotations.setCall(allocator, statement, .{ .consumes_auto_deinit = operand });
                                }
                            }
                            const partial = explicit and !through and path.items.len != 0;
                            if (partial) {
                                // A custom destructor needs a complete receiver. Its
                                // partial-storage fallback is a different cleanup plan.
                                var parent = graph.binding(binding).ty;
                                for (path.items) |projection| {
                                    if (!value_shape.independentFields(graph, parent) or @import("../global/types.zig").hasDestructor(graph, parent))
                                        return error.UnsupportedCleanup;
                                    parent = value_shape.projectedType(graph, parent, projection) orelse return error.UnsupportedCleanup;
                                }
                            }
                            if (explicit and !through) try requireOwner(allocator, graph, boundary.items, value_ports.items, binding, owner.?[1].region, path.items, statement, .destroy, &sites, &activation_ops);
                            const owner_path = custodyPath(path.items);
                            const custody = if (owner_path.len == 0 or (through and owner != null)) owner.?[0] else blk: {
                                const leaf = findValuePort(value_ports.items, binding, owner_path, .value_custody) orelse
                                    findValuePort(boundary.items, binding, owner_path, .value_custody) orelse return error.UnsupportedCleanup;
                                break :blk leaf.property;
                            };
                            const projected = owner == null or partial;
                            // Every destruction has the same postcondition. A
                            // destructor call delays it until normal return.
                            var retirement: std.ArrayList(effect_instruction.Instruction) = .empty;
                            const whole = !projected and block.cleanup != .field;
                            if (whole or owner_path.len != 0)
                                try retireSubtree(arena, boundary.items, value_ports.items, binding, owner_path, &retirement);
                            if (whole) try vacate(arena, &retirement, owner.?[1]);
                            // The selecting operand now names the vacant position.
                            // Reads still require custody. Earlier copies keep their
                            // old version, including copies made by the destructor.
                            if (retiring_slot) |writer| {
                                const field = writer.selection.?.owner orelse return error.UnsupportedProjection;
                                if (field.region != custody.region) return error.UnsupportedProjection;
                                try retirement.append(arena, .{ .operation = .{ .property = .{
                                    .target = fieldVersion(writer.region),
                                    .source = fieldVersion(field.region),
                                    .action = .copy,
                                } } });
                            }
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
                                try appendInstructions(allocator, edge_arena.allocator(), &identity, operations.items, edge.destination, &row.transitions);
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
                                const direct = owner != null and owner.?[0].region == receiver;

                                // Materialize the consuming argument in lexical storage.
                                // Only normal returns reach the storage retirement below.
                                const open = startLexicalStorage(receiver, true) ++ [_]effect_instruction.Instruction{.{
                                    .operation = .{ .property = .{ .target = .{ .region = receiver, .kind = .custody }, .source = custody, .action = .move_linear } },
                                    .diagnostic = try recordDiagnostic(allocator, &sites, statement, DiagnosticSite.cleanup_retirement_step),
                                }} ++
                                    [_]effect_instruction.Instruction{booleanWrite(.{ .region = receiver, .kind = .occupancy }, true)};
                                var arguments_ops: std.ArrayList(effect_instruction.Instruction) = .empty;
                                try arguments_ops.appendSlice(arena, activation_ops.items);
                                if (!explicit) try arguments_ops.append(arena, guardInstruction(owner.?[1], true));
                                if (block.cleanup == .field and owner_path.len != 0) {
                                    // The envelope can remain occupied after explicit
                                    // field destruction. Skip only the vacant child.
                                    const available: effect_instruction.Instruction = .{ .operation = .{ .property = .{
                                        .target = custody,
                                        .action = .{ .require_available = true },
                                    } } };
                                    var vacant = available;
                                    vacant.operation.property.action = .{ .require_available = false };
                                    var skip: effect_instruction.Instruction.Cursor = .{ .remaining = &.{ guardInstruction(owner.?[1], true), vacant } };
                                    try row.transitions.ensureUnusedCapacity(allocator, 1);
                                    row.transitions.appendAssumeCapacity(.{
                                        .effect = try identity.publishOnInterface(allocator, &skip),
                                        .target = edge.destination,
                                    });
                                    try arguments_ops.append(arena, available);
                                }
                                // Check the carrier after the activation guards. A
                                // temporary receiver cannot authorize its own extraction.
                                if (!through and !explicit and owner.?[1].kind == .occupancy)
                                    try arguments_ops.append(arena, try placeGrant(allocator, &sites, statement, owner.?[1].region, .write));
                                if (!direct) try arguments_ops.appendSlice(arena, &open);
                                const mapping = try arena.alloc(u32, callee.inputs.len);
                                var origins: std.ArrayList(?Property) = .empty;
                                for (callee.inputs, mapping, 0..) |formal, *slot, ordinal| {
                                    if (formal.projections.len == 0) {
                                        slot.* = try propertyCoordinate(ports.items, .{ .region = receiver, .kind = if (formal.property.kind == .generation_snapshot) .generation else formal.property.kind });
                                        continue;
                                    }
                                    if (formal.projections[0] != .dereference) return error.UnsupportedCleanup;
                                    const selected = try std.mem.concat(arena, Projection, &.{ path.items, formal.projections[1..] });
                                    if (formal.property.kind == .value_custody or formal.property.kind == .value_generation) {
                                        const leaf = findValuePort(value_ports.items, binding, selected, .value_custody) orelse
                                            findValuePort(boundary.items, binding, selected, .value_custody) orelse return error.UnsupportedCleanup;
                                        slot.* = try propertyCoordinate(ports.items, if (formal.property.kind == .value_generation) fieldVersion(leaf.property.region) else leaf.property);
                                        continue;
                                    }
                                    const reference = storedReference(boundary.items, &snapshots, binding, selected) orelse return error.UnsupportedCleanup;
                                    if (formal.property.kind == .generation and try isAddressPort(graph, formal) and hasBackingPort(callee.inputs, formal.property.region))
                                        try validateBacking(snapshots.checked_inputs.items, allocator, arena, reference, statement, &sites, &arguments_ops);
                                    slot.* = try bindReference(graph, arena, ports.items, callee, ordinal, reference, &origins);
                                }
                                if (!direct) try retirement.appendSlice(arena, &.{
                                    booleanWrite(.{ .region = receiver, .kind = .occupancy }, false),
                                    .{ .operation = .{ .retire_storage = receiver }, .diagnostic = try recordDiagnostic(allocator, &sites, statement, DiagnosticSite.cleanup_retirement_step) },
                                });
                                const call: EffectSummary.CallTransition = .{
                                    .input_count = callee.inputs.len,
                                    .coordinates = mapping,
                                    .origins = origins.items,
                                    .arguments = arguments_ops.items,
                                    .continuation = retirement.items,
                                };
                                try row.transitions.ensureUnusedCapacity(allocator, effects.len + 1);
                                var context: DiagnosticProjection = .{ .sites = &sites, .source_sites = callee.diagnostic_sites, .call = statement };
                                for (effects) |*alternative| {
                                    row.transitions.appendAssumeCapacity(.{
                                        .effect = try alternative.bindDiagnostics(allocator, .{ .context = &context, .resolve = DiagnosticProjection.resolve }),
                                        .call_transition = call,
                                        .target = edge.destination,
                                    });
                                }
                                if (explicit) continue;
                                const vacant = try publishGuard(allocator, &identity, owner.?[1], false);
                                row.transitions.appendAssumeCapacity(.{ .effect = vacant, .target = edge.destination });
                            } else {
                                const variants = if (cleanup.deinit_fn == null)
                                    @import("../global/types.zig").variants(graph, graph.binding(binding).ty)
                                else
                                    null;
                                var operations: std.ArrayList(effect_instruction.Instruction) = .empty;
                                defer operations.deinit(allocator);
                                const diagnostic = try internSite(allocator, &sites, cleanup_site);
                                if (variants) |range| {
                                    var vacant_stream: effect_instruction.Instruction.Cursor = .{ .remaining = &.{guardInstruction(owner.?[1], false)} };
                                    try row.transitions.ensureUnusedCapacity(allocator, 1);
                                    row.transitions.appendAssumeCapacity(.{
                                        .effect = try identity.publishOnInterface(allocator, &vacant_stream),
                                        .target = edge.destination,
                                    });
                                    try operations.append(allocator, guardInstruction(owner.?[1], true));
                                    for (graph.variants.items[range.start..][0..range.len], 0..) |variant, ordinal| {
                                        const payload = variant.payload_type orelse continue;
                                        if (!value_shape.containsCustody(graph, payload)) continue;
                                        const tag = variantTag(boundary.items, value_ports.items, binding, @intCast(ordinal)) orelse return error.UnsupportedCleanup;
                                        var check = guardInstruction(tag, false);
                                        check.diagnostic = diagnostic;
                                        try operations.append(allocator, check);
                                    }
                                    try clearOwner(allocator, &operations, owner.?);
                                } else {
                                    var check = guardInstruction(owner.?[1], false);
                                    check.diagnostic = diagnostic;
                                    try operations.append(allocator, check);
                                }
                                try appendInstructions(allocator, edge_arena.allocator(), &identity, operations.items, edge.destination, &row.transitions);
                            }
                            continue;
                        }
                    }
                    try row.transitions.ensureUnusedCapacity(allocator, 1);
                    const effect = switch (block.action) {
                        .destination => unreachable,
                        .evaluate => |operand| {
                            var reads: std.ArrayList(effect_instruction.Instruction) = .empty;
                            defer reads.deinit(allocator);
                            try self.requirePlainValue(allocator, graph, operand, input, boundary.items, &snapshots, &locals, ports.items, &sites, &reads);
                            try appendInstructions(allocator, edge_arena.allocator(), &identity, reads.items, edge.destination, &row.transitions);
                            continue;
                        },
                        .none => identity.share(),
                        .leave_scope => |scope| blk: {
                            const block_nodes = graph.blocks.items[@intFromEnum(scope)].nodes;
                            var operations: std.ArrayList(effect_instruction.Instruction) = .empty;
                            defer operations.deinit(allocator);
                            for (graph.node_refs.items[block_nodes.start..][0..block_nodes.len]) |site| {
                                const node = graph.node(site).content;
                                if (node != .binding_declaration) continue;
                                const region = lexicalBindingRegion(&snapshots, node.binding_declaration) orelse continue;
                                try operations.append(allocator, .{
                                    .operation = .{ .end_storage_lifetime = .{ .region = region, .cause = .scope } },
                                });
                            }
                            if (operations.items.len == 0) break :blk identity.share();
                            try appendInstructions(allocator, edge_arena.allocator(), &identity, operations.items, edge.destination, &row.transitions);
                            continue;
                        },
                        .statement => |statement| blk: {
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
                                        try self.lowerArgument(allocator, graph, arguments[1].value, input, boundary.items, &snapshots, &locals, ports.items, &sites, &reads);
                                        const slot = output_slot orelse return error.InvalidInterface;
                                        const region = slot.region;
                                        const destination: ReferenceOperand = .{
                                            .region = region,
                                            .observation = .{ .region = region, .kind = .generation_snapshot },
                                        };
                                        try reads.append(allocator, .{ .operation = .{ .access_observation = .{
                                            .origin = destination.selection(),
                                            .use = .{ .write = .{
                                                .validation = try observationValidation(allocator, destination, statement, .write, &sites),
                                                .operands = &.{},
                                                .read_authority = try recordDiagnostic(allocator, &sites, statement, DiagnosticSite.read_authority_step),
                                                .authority = try recordDiagnostic(allocator, &sites, statement, DiagnosticSite.write_authority_step),
                                                .mode = .{ .initialize = try recordDiagnostic(allocator, &sites, statement, DiagnosticSite.output_vacancy_step) },
                                            } },
                                        } } });
                                    }
                                    try appendInstructions(allocator, edge_arena.allocator(), &identity, reads.items, edge.destination, &row.transitions);
                                    continue;
                                }
                                if (transfer.value == .depend_on or transfer.value == .restrict_reference) {
                                    const update = write orelse return error.UnsupportedBody;
                                    const target = ports.items[update.target];
                                    if (target.kind != .reference_origin or update.field != null or
                                        value_shape.describe(graph, graph.binding(update.binding orelse return error.UnsupportedBody).ty) != .reference)
                                        return error.UnsupportedBody;
                                    const arguments = try selectedCallArguments(graph, call.input, function_info.input);
                                    if (arguments.len != 2) return error.InvalidInterface;
                                    var ops: std.ArrayList(effect_instruction.Instruction) = .empty;
                                    defer ops.deinit(allocator);
                                    const source = try self.forwardedObservationOperand(arguments[0].value);
                                    const anchor = try self.forwardedObservationOperand(arguments[1].value);
                                    try accessValue(allocator, graph, boundary.items, &snapshots, source, .read, &sites, &ops);
                                    try accessValue(allocator, graph, boundary.items, &snapshots, anchor, .read, &sites, &ops);
                                    const borrow = primitive == .trusted_opaque_borrow;
                                    if (borrow and !value_shape.isPlainValue(graph, value_shape.describe(graph, graph.binding(update.binding.?).ty).reference.child))
                                        return error.UnsupportedOpaquePayload;
                                    const original = try resolveStoredObservation(graph, allocator, boundary.items, &snapshots, source, &.{}, false) orelse return error.UnsupportedProjection;
                                    const bound = try resolveStoredObservation(graph, allocator, boundary.items, &snapshots, anchor, &.{}, false) orelse return error.UnsupportedProjection;
                                    if (bound.bundle_region == target.region) return error.UnsupportedBody;
                                    try transportObservation(allocator, target.region, original, statement, &sites, &ops);
                                    try ops.append(allocator, .{
                                        .operation = .{ .observe = .{ .destination = target.region, .source = bound, .mode = if (borrow) .borrow else .restrict } },
                                        .diagnostic = try recordDiagnostic(allocator, &sites, statement, DiagnosticSite.read_backing_step),
                                    });
                                    try appendInstructions(allocator, edge_arena.allocator(), &identity, ops.items, edge.destination, &row.transitions);
                                    continue;
                                }
                                const receipt_check = transfer.value == .empty and function_info.output.len == 0 and transfer.requires_storage_input != null;
                                const fresh = transfer.value == .fresh_storage;
                                const derived = transfer.value == .selected_storage;
                                const view = transfer.value == .reference_view and !registry.preservesReferenceStorage(graph, function_info);
                                const attach = (fresh or derived or view or transfer.value == .inherited_storage or transfer.value == .inherited_reference) and function_info.output.len == 1;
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
                                    const payload_result = if (slot_transfer)
                                        try opaqueResult(graph, function_info, movement.?, write, ports.items)
                                    else
                                        null;
                                    for (arguments) |argument| {
                                        // Only transient anchors can use an enclosing footprint.
                                        // Retain the full operand for the lifetime check below.
                                        const operand = for (transfer.required_live_inputs) |path| {
                                            if (path.input_index >= formals.len) return error.InvalidInterface;
                                            if (!attach and std.mem.eql(u8, graph.text(formals[path.input_index].name), graph.text(argument.name)))
                                                break try borrowFootprint(graph, argument.value, .read_write);
                                        } else argument.value;
                                        try self.lowerArgument(allocator, graph, operand, input, boundary.items, &snapshots, &locals, ports.items, &sites, &reads);
                                    }
                                    var dependency: ?ReferenceOperand = if (view)
                                        try resolveReference(graph, allocator, boundary.items, &snapshots, try self.forwardedObservationOperand(try primitiveArgument(graph, formals, arguments, 0)), &.{})
                                    else
                                        null;
                                    for (transfer.required_live_inputs) |path| {
                                        if (path.projections.len != 0 or path.storage_domain != null) return error.UnsupportedBody;
                                        const argument = try self.forwardedObservationOperand(try primitiveArgument(graph, formals, arguments, path.input_index));
                                        if (attach) {
                                            if (dependency != null) return error.InvalidInterface;
                                            dependency = try observeReference(allocator, graph, boundary.items, &snapshots, argument, statement, &sites, &reads);
                                        } else {
                                            try requireStorageAccess(allocator, graph, boundary.items, &snapshots, argument, statement, .observe, &sites, &reads);
                                        }
                                    }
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
                                            try requireObservationAccess(allocator, reference, statement, .{ .opaque_slot = snapshots.checked_inputs.items }, &sites, &reads);
                                        } else return error.UnsupportedBody;
                                    }
                                    if (payload_result) |target| try reads.append(allocator, booleanWrite(target, true));
                                    if (transfer.requires_storage_input orelse transfer.consumes_storage_input) |ordinal| {
                                        const demand = try primitiveArgument(graph, formals, arguments, ordinal);
                                        const source: ValueSource = .{ .site = demand, .path = &.{} };
                                        const receipt = try source.property(allocator, graph, boundary.items, &snapshots, .acquisition_receipt);
                                        if (fresh) {
                                            const site = if (write) |update| callProjection(graph, update.operand).site else statement;
                                            const region = try privateBacking(graph, site);
                                            try reads.append(allocator, .{
                                                .operation = .{ .establish_storage = .{
                                                    .receipt = receipt,
                                                    .region = region,
                                                    .vacant = try recordDiagnostic(allocator, &sites, statement, DiagnosticSite.cleanup_retirement_step),
                                                } },
                                                .diagnostic = try recordDiagnostic(allocator, &sites, statement, DiagnosticSite.receipt_required_step),
                                            });
                                            try transportObservation(allocator, region, dependency orelse return error.InvalidInterface, statement, &sites, &reads);
                                            dependency = .{ .region = region, .observation = .{ .region = region, .kind = .generation } };
                                        } else try appendAccessCheck(allocator, &sites, &reads, statement, DiagnosticSite.receipt_required_step, .{
                                            .target = receipt,
                                            .action = if (transfer.consumes_storage_input != null) .consume_receipt else .{ .require_available = true },
                                        });
                                    }
                                    var backing: ?u32 = null;
                                    if (transfer.observed_storage_input) |path| {
                                        if (path.storage_domain != null) return error.UnsupportedBody;
                                        const operand = try primitiveArgument(graph, formals, arguments, path.input_index);
                                        const address = if (path.projections.len == 0)
                                            try resolveReadReference(graph, allocator, boundary.items, &snapshots, operand, &sites, &reads)
                                        else
                                            try resolveReference(graph, allocator, boundary.items, &snapshots, operand, path.projections);
                                        backing = address.bundle_region;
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
                                        const result = value_shape.Value.fromType(graph, graph.binding(update.binding orelse return error.UnsupportedBody).ty);
                                        if (if (derived or view or transfer.value == .inherited_reference) result.shape != .reference else !result.carries_address)
                                            return error.UnsupportedStorageEstablishment;
                                        const source = dependency orelse return error.InvalidInterface;
                                        if (fresh or derived) {
                                            try transportObservation(allocator, target.region, source, statement, &sites, &reads);
                                            if (derived) try reads.append(allocator, .{ .operation = .{ .derive_storage = .{
                                                .target = target.region,
                                                .backing = backing orelse return error.UnsupportedStorageEstablishment,
                                            } } });
                                        } else {
                                            try reads.append(allocator, .{
                                                .operation = .{ .observe = .{ .source = source, .destination = target.region, .mode = .lifetime } },
                                                .diagnostic = try recordDiagnostic(allocator, &sites, statement, DiagnosticSite.read_backing_step),
                                            });
                                        }
                                    };
                                    try appendInstructions(allocator, edge_arena.allocator(), &identity, reads.items, edge.destination, &row.transitions);
                                    continue;
                                }
                            }
                            if (write) |update| {
                                const target = ports.items[update.target];
                                if (update.kind == .owner) {
                                    if (update.field != null) return error.UnsupportedBody;
                                    const binding = update.binding orelse return error.UnsupportedBody;
                                    var operations: std.ArrayList(effect_instruction.Instruction) = .empty;
                                    defer operations.deinit(allocator);
                                    const occupied = ownerPorts(target.region)[1];
                                    try appendAccessCheck(allocator, &sites, &operations, statement, DiagnosticSite.cleanup_retirement_step, .{
                                        .target = occupied,
                                        .action = .{ .require = false },
                                    });
                                    try self.evaluateOwner(allocator, graph, update.operand, binding, input, boundary.items, &snapshots, &locals, ports.items, &sites, &operations);
                                    try operations.append(allocator, booleanWrite(occupied, true));
                                    if (block.operand == .replacement and node == .pointer_assignment) {
                                        // Only the observation used for this write sees
                                        // the new value. Earlier copies remain stale.
                                        const place = Place.indirect(graph, &snapshots, node.pointer_assignment.pointer) orelse return error.UnsupportedReplacement;
                                        if (place.via) |via| try transportObservation(allocator, via.observation.region, .current(target.region), statement, &sites, &operations);
                                    }
                                    try appendInstructions(allocator, edge_arena.allocator(), &identity, operations.items, edge.destination, &row.transitions);
                                    continue;
                                }
                                if (update.kind == .reference) {
                                    const binding = update.binding orelse return error.UnsupportedBody;
                                    var operations: std.ArrayList(effect_instruction.Instruction) = .empty;
                                    defer operations.deinit(allocator);
                                    const rhs = graph.node(update.operand).content;
                                    const moving = rhs == .move_value;
                                    const source = if (moving) rhs.move_value else update.operand;
                                    const shape = value_shape.describe(graph, graph.binding(binding).ty);
                                    if (moving or update.field != null or (shape != .record and shape != .choice))
                                        try accessValue(allocator, graph, boundary.items, &snapshots, source, if (moving) .take else .read, &sites, &operations);
                                    if (update.field) |field| {
                                        if (findValuePort(value_ports.items, binding, field, .value_occupied)) |occupied|
                                            try appendAccessCheck(allocator, &sites, &operations, statement, DiagnosticSite.write_occupancy_step, booleanCheck(occupied.property.region, .value_occupied));
                                    }
                                    const prefix = update.field orelse &.{};
                                    if (shape == .record or shape == .choice) {
                                        if (!moving and (update.field == null or target.kind == .generation or target.kind == .occupancy))
                                            try self.lowerArgument(allocator, graph, source, input, boundary.items, &snapshots, &locals, ports.items, &sites, &operations);
                                        for (value_ports.items) |leaf| {
                                            if (leaf.binding != binding or leaf.projections.len == 0) continue;
                                            const relative = leaf.relativeTo(prefix) orelse continue;
                                            if (leaf.property.kind != .local_control and leaf.property.kind != .value_occupied) continue;
                                            if (update.field != null and leaf.property.kind == .value_occupied) continue;
                                            if (!moving and leaf.property.kind == .local_control) try self.requireProjectedPlainValue(allocator, graph, source, relative, input, boundary.items, &snapshots, &locals, ports.items, &sites, &operations);
                                            try operations.append(allocator, booleanWrite(leaf.property, true));
                                        }
                                    }
                                    const operand = graph.node(update.operand).content;
                                    if (update.field == null and operand == .virtualize) {
                                        const descriptor = graph.virtualizes.items[@intFromEnum(operand.virtualize)];
                                        try self.verifyVirtualDescriptor(descriptor);
                                        const reference = try observeReference(allocator, graph, boundary.items, &snapshots, descriptor.value, update.operand, &sites, &operations);
                                        const leaf = findValuePort(value_ports.items, binding, &.{}, .reference_origin) orelse return error.UnsupportedVirtual;
                                        try transportObservation(allocator, leaf.property.region, reference, update.operand, &sites, &operations);
                                    } else {
                                        const first = operations.items.len;
                                        try self.transferValue(allocator, graph, boundary.items, &snapshots, binding, source, .{ .subtree = prefix }, &sites, &operations);
                                        if (update.field != null or graph.node(statement).content == .assignment) {
                                            for (operations.items[first..]) |*instruction| {
                                                if (instruction.operation == .property and instruction.operation.property.target.kind.isReceipt())
                                                    return error.UnsupportedAcquisition;
                                                instruction.parallel_copy = true;
                                            }
                                        }
                                    }
                                    try commitPlaces(allocator, result_places, binding, prefix, statement, &sites, &operations);
                                    if (update.field == null) {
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
                                    }
                                    try appendInstructions(allocator, edge_arena.allocator(), &identity, operations.items, edge.destination, &row.transitions);
                                    continue;
                                }
                                const value = graph.node(update.operand).content;
                                if (update.kind == .initialization or (update.kind == .choice_tag and value == .choice_literal)) {
                                    var operations: std.ArrayList(effect_instruction.Instruction) = .empty;
                                    defer operations.deinit(allocator);
                                    try self.requirePlainValue(allocator, graph, update.operand, input, boundary.items, &snapshots, &locals, ports.items, &sites, &operations);
                                    const statement_node = graph.node(statement).content;
                                    if (statement_node == .binding_declaration and Property.isLexicalRegion(target.region) and target.kind == .occupancy) {
                                        const binding = graph.binding(statement_node.binding_declaration);
                                        try operations.appendSlice(allocator, &startLexicalStorage(target.region, binding.mutability != .constant));
                                        try operations.append(allocator, clearStorageCustody(target.region));
                                    } else if (target.kind == .occupancy) {
                                        try operations.append(allocator, try placeGrant(allocator, &sites, statement, target.region, .write));
                                    }
                                    const bit = if (update.kind == .choice_tag)
                                        try choiceTag(graph, value.choice_literal.choice_type, value.choice_literal.variant)
                                    else
                                        true;
                                    try operations.append(allocator, .{ .operation = .{ .property = .{
                                        .target = target,
                                        .action = .{ .set = bit },
                                    } } });
                                    if (update.binding) |binding| try commitPlaces(allocator, result_places, binding, update.field orelse &.{}, statement, &sites, &operations);
                                    try appendInstructions(allocator, edge_arena.allocator(), &identity, operations.items, edge.destination, &row.transitions);
                                    continue;
                                }
                                const operation: effect_instruction.Instruction.PropertyOperation =
                                    if (value == .binding_use and locals.contains(value.binding_use))
                                        .{ .target = target, .source = ports.items[locals.get(value.binding_use).?], .action = .copy }
                                    else if (update.kind == .choice_tag) choice: {
                                        if (value != .binding_use) return error.UnsupportedBody;
                                        const coordinate = choiceCoordinate(&locals, boundary.items, value.binding_use) orelse return error.UnsupportedBody;
                                        break :choice .{ .target = target, .source = ports.items[coordinate], .action = .copy };
                                    } else switch (try relocation.resolveControl(graph, input, update.operand)) {
                                        .literal => |boolean| .{ .target = target, .action = .{ .set = boolean } },
                                        .input => |ordinal| .{ .target = target, .source = .{ .region = @intCast(ordinal), .kind = .control }, .action = .copy },
                                    };
                                var instructions: effect_instruction.Instruction.Cursor = .{ .remaining = &.{.{ .operation = .{ .property = operation } }} };
                                break :blk try identity.publishOnInterface(allocator, &instructions);
                            }
                            if (staticStore(graph, node)) |store| {
                                var operations: std.ArrayList(effect_instruction.Instruction) = .empty;
                                defer operations.deinit(allocator);
                                try self.requirePlainValue(allocator, graph, store.value, input, boundary.items, &snapshots, &locals, ports.items, &sites, &operations);
                                try requireModuleAccess(allocator, &operations, &sites, statement, store.binding, true);
                                try appendInstructions(allocator, edge_arena.allocator(), &identity, operations.items, edge.destination, &row.transitions);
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
                                        if (ownerRegion(boundary.items, value_ports.items, binding)) |region| {
                                            var operations: std.ArrayList(effect_instruction.Instruction) = .empty;
                                            defer operations.deinit(allocator);
                                            std.mem.reverse(Projection, path.items);
                                            try requireOwner(allocator, graph, boundary.items, value_ports.items, binding, region, path.items, statement, .write, &sites, &operations);
                                            try self.requirePlainValue(allocator, graph, store.value, input, boundary.items, &snapshots, &locals, ports.items, &sites, &operations);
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
                                            for ([_][]const FlowPublication.Port{ boundary.items, value_ports.items }) |layout| {
                                                for (layout) |leaf| {
                                                    if (leaf.binding != binding or !leaf.property.kind.isReceipt()) continue;
                                                    if (!try pathsMayOverlap(graph, graph.binding(binding).ty, path.items, leaf.projections)) continue;
                                                    try appendAccessCheck(allocator, &sites, &operations, statement, DiagnosticSite.receipt_vacancy_step, .{
                                                        .target = leaf.property,
                                                        .action = .{ .require_available = false },
                                                    });
                                                }
                                            }
                                            // Bytes of an initialized plain field
                                            // carry no independent safety state.
                                            try appendInstructions(allocator, edge_arena.allocator(), &identity, operations.items, edge.destination, &row.transitions);
                                            continue;
                                        }
                                    }
                                }
                                const pointer_site = switch (storage) {
                                    .indirect => |pointer| pointer,
                                    .direct => |target| direct: {
                                        const address = store.address orelse return error.UnsupportedBody;
                                        if (graph.node(address).content.address_of != target) return error.UnsupportedBody;
                                        break :direct address;
                                    },
                                };
                                const pointer_type = graph.node(pointer_site).ty orelse return error.UnsupportedBody;
                                const pointer = graph.semanticType(pointer_type);
                                if (pointer != .pointer or pointer.pointer.mutability != .read_write)
                                    return error.UnsupportedBody;
                                const projected = path.items.len != 0;
                                var selected_type = pointer.pointer.child;
                                std.mem.reverse(Projection, path.items);
                                for (path.items) |projection| {
                                    // An indirect write cannot silently preserve a stored
                                    // observation after mutating its address representation.
                                    if (projection == .field and (!value_shape.independentFields(graph, selected_type) or
                                        value_shape.Value.fromType(graph, selected_type).observesStorage()))
                                        return error.UnsupportedBody;
                                    selected_type = value_shape.projectedType(graph, selected_type, projection) orelse return error.UnsupportedBody;
                                }
                                const structural = !projected and valueFact(graph, selected_type) == null;
                                if (projected and !value_shape.isPlainValue(graph, selected_type)) return error.UnsupportedBody;
                                if (structural and !value_shape.supportsRecordStore(graph, selected_type)) return error.UnsupportedProjection;
                                var operations: std.ArrayList(effect_instruction.Instruction) = .empty;
                                defer operations.deinit(allocator);
                                try accessValue(allocator, graph, boundary.items, &snapshots, pointer_site, .read, &sites, &operations);
                                const reference = try resolveReference(graph, allocator, boundary.items, &snapshots, pointer_site, &.{});
                                const region = reference.region;
                                for (boundary.items) |root| {
                                    if (root.property.region != region or root.property.kind != .generation or root.projections.len != 0) continue;
                                    try requireIntact(.value, allocator, graph, boundary.items, null, root.binding, path.items, statement, DiagnosticSite.write_occupancy_step, &sites, &operations);
                                    break;
                                }
                                var operands: std.ArrayList(effect_instruction.Instruction) = .empty;
                                defer operands.deinit(allocator);
                                if (store.selection) |selection| {
                                    if (selection == .index)
                                        try self.requirePlainValue(allocator, graph, selection.index, input, boundary.items, &snapshots, &locals, ports.items, &sites, &operands);
                                }
                                if (structural) {
                                    try self.lowerArgument(allocator, graph, store.value, input, boundary.items, &snapshots, &locals, ports.items, &sites, &operands);
                                } else try self.requirePlainValue(allocator, graph, store.value, input, boundary.items, &snapshots, &locals, ports.items, &sites, &operands);
                                try operations.append(allocator, try storageWrite(allocator, &sites, statement, reference, projected, operands.items));
                                if (structural) {
                                    const root = FlowPublication.Port.placeRoot(boundary.items, region) orelse return error.UnsupportedProjection;
                                    if (reference.originProperty() != null or root.projections.len != 0 or graph.node(pointer_site).content != .binding_use or
                                        graph.node(pointer_site).content.binding_use != root.binding) return error.UnsupportedProjection;
                                    const first = operations.items.len;
                                    try self.transferValue(allocator, graph, boundary.items, &snapshots, root.binding, store.value, .pointee, &sites, &operations);
                                    if (operations.items.len == first) return error.UnsupportedProjection;
                                    for (operations.items[first..]) |*op| op.parallel_copy = true;
                                    for (boundary.items) |leaf| {
                                        if (leaf.binding == root.binding and leaf.stored_observation)
                                            try reflectProjection(allocator, graph, boundary.items, leaf, &operations);
                                    }
                                }
                                try appendInstructions(allocator, edge_arena.allocator(), &identity, operations.items, edge.destination, &row.transitions);
                                continue;
                            }
                            if (node == .binding_declaration) {
                                const local = node.binding_declaration;
                                if (graph.binding(local).initialization == null) {
                                    if (ownerRegion(boundary.items, value_ports.items, local)) |region| {
                                        const owner = ownerPorts(region);
                                        var instructions: effect_instruction.Instruction.Cursor = .{ .remaining = &.{
                                            .{ .operation = .{ .property = .{ .target = owner[0], .action = .clear_custody } } },
                                            booleanWrite(owner[1], false),
                                        } };
                                        break :blk try identity.publishOnInterface(allocator, &instructions);
                                    }
                                }
                                if (acquisitions.get(local)) |acquisition| {
                                    const coordinate = locals.get(local) orelse return error.UnsupportedAcquisition;
                                    var stream: effect_instruction.Instruction.Cursor = .{ .remaining = &.{
                                        .{
                                            .operation = .{ .property = .{ .target = acquisition.receipt, .action = .{ .require_available = false } } },
                                            .diagnostic = try recordDiagnostic(allocator, &sites, statement, DiagnosticSite.receipt_vacancy_step),
                                        },
                                        booleanWrite(ports.items[coordinate], false),
                                        booleanWrite(acquisition.outcome, false),
                                    } };
                                    break :blk try identity.publishOnInterface(allocator, &stream);
                                }
                                if (lexicalBindingRegion(&snapshots, local)) |region| {
                                    if (graph.binding(local).initialization != null) return error.UnsupportedBody;
                                    var stream = startLexicalStorage(region, graph.binding(local).mutability != .constant) ++ [_]effect_instruction.Instruction{
                                        booleanWrite(.{ .region = region, .kind = .occupancy }, false),
                                        clearStorageCustody(region),
                                    };
                                    var instructions: effect_instruction.Instruction.Cursor = .{ .remaining = &stream };
                                    break :blk try identity.publishOnInterface(allocator, &instructions);
                                }
                                if (snapshots.coordinates.get(local)) |slot| {
                                    const region = slot.region;
                                    const initializer = graph.binding(local).initialization orelse return error.UnsupportedBody;
                                    var operations: std.ArrayList(effect_instruction.Instruction) = .empty;
                                    defer operations.deinit(allocator);
                                    try accessValue(allocator, graph, boundary.items, &snapshots, initializer, .read, &sites, &operations);
                                    var source = if (slot.copy_from) |producer|
                                        ReferenceOperand.stored(producer)
                                    else if (slot.selection) |selection|
                                        selection.source orelse return error.UnsupportedBody
                                    else
                                        try resolveReference(graph, allocator, boundary.items, &snapshots, initializer, &.{});
                                    if (slot.copy_from == null and graph.node(initializer).content == .address_of) {
                                        if (slot.selection) |selection| {
                                            try requireObservationAccess(allocator, source, initializer, .address, &sites, &operations);
                                            if (selection.owner) |field| source.projection = fieldVersion(field.region);
                                        }
                                    }
                                    try transportObservation(allocator, region, source, initializer, &sites, &operations);
                                    try appendInstructions(allocator, edge_arena.allocator(), &identity, operations.items, edge.destination, &row.transitions);
                                    continue;
                                }
                                const declaration = graph.binding(node.binding_declaration);
                                const ty = graph.semanticType(declaration.ty);
                                if (ty == .builtin and ty.builtin == .Bool) {
                                    if (declaration.mutability != .constant or declaration.deferred_initialization)
                                        return error.UnsupportedBody;
                                    _ = try relocation.resolveControl(graph, input, declaration.initialization orelse return error.UnsupportedBody);
                                    break :blk identity.share();
                                }
                            }
                            if (node == .abort_statement) {
                                var stop: effect_instruction.Instruction.Cursor = .{ .remaining = &.{.{ .operation = .stop }} };
                                break :blk try identity.publishOnInterface(allocator, &stop);
                            }
                            return error.UnsupportedBody;
                        },
                        .condition => |condition| blk: {
                            const expected = edge.outcome == .matched;
                            if (condition.choice_test) |test_info| {
                                const choice = graph.node(test_info.choice_value).content;
                                if (choice == .binding_use and valueFact(graph, test_info.choice_type) == .choice_tag) {
                                    const coordinate = choiceCoordinate(&locals, boundary.items, choice.binding_use) orelse return error.UnsupportedBody;
                                    const tag = try choiceTag(graph, test_info.choice_type, test_info.variant);
                                    const matches = expected == test_info.then_has_variant;
                                    break :blk try publishGuard(allocator, &identity, ports.items[coordinate], matches == tag);
                                }
                            }
                            if (condition.operands_evaluated) {
                                if (acquisitionGuard(graph, condition.expression, &acquisitions)) |guard|
                                    break :blk try publishGuard(allocator, &identity, guard.outcome, guard.success == expected);
                                break :blk identity.share();
                            }
                            const value = graph.node(condition.expression).content;
                            const local = if (value == .binding_use) locals.get(value.binding_use) else null;
                            const property = if (local) |coordinate| ports.items[coordinate] else control: {
                                switch (try relocation.resolveControl(graph, input, condition.expression)) {
                                    .literal => |boolean| if (boolean == expected) break :blk identity.share() else continue,
                                    .input => |ordinal| break :control Property{ .region = @intCast(ordinal), .kind = .control },
                                }
                            };
                            break :blk try publishGuard(allocator, &identity, property, expected);
                        },
                        .propagate => |site| {
                            const propagation = graph.error_propagations.items[@intFromEnum(graph.node(site).content.error_propagation)];
                            const expression = propagation.errable_value;
                            const ty = graph.node(expression).ty orelse return error.UnsupportedBody;
                            // A tag alone transports the entire safety state only
                            // when neither payload has observations or custody.
                            if (results.len != 1 or valueFact(graph, ty) != .choice_tag or
                                valueFact(graph, graph.binding(results[0]).ty) != .choice_tag) return error.UnsupportedBody;
                            const failed = edge.outcome == .matched;
                            const tag = try choiceTag(graph, ty, propagation.error_variant);
                            var operations: std.ArrayList(effect_instruction.Instruction) = .empty;
                            defer operations.deinit(allocator);
                            if (try choicePredicate(graph, expression, &captured_results, &locals, boundary.items, ports.items)) |predicate|
                                try operations.append(allocator, guardInstruction(predicate, failed == tag));
                            if (failed) {
                                const target = ports.items[locals.get(results[0]) orelse return error.InvalidInterface];
                                try operations.append(allocator, booleanWrite(target, try choiceTag(graph, propagation.propagated_errable_type, propagation.propagated_error_variant)));
                            }
                            try appendInstructions(allocator, edge_arena.allocator(), &identity, operations.items, edge.destination, &row.transitions);
                            continue;
                        },
                        .choice_value => |expression| blk: {
                            if (ownerSwitch(boundary.items, value_ports.items, graph, expression)) |choice| {
                                const diagnostic = try recordDiagnostic(allocator, &sites, expression, DiagnosticSite.read_occupancy_step);
                                var stream: effect_instruction.Instruction.Cursor = .{ .remaining = &.{.{
                                    .operation = .{ .property = .{ .target = ownerPorts(choice.region)[1], .action = .{ .require = true } } },
                                    .diagnostic = diagnostic,
                                }} };
                                break :blk try identity.publishOnInterface(allocator, &stream);
                            }
                            const selected = graph.node(expression).content;
                            if (selected == .binding_use and variantTag(boundary.items, value_ports.items, selected.binding_use, 0) != null)
                                break :blk identity.share();
                            if (plainProjectedChoice(graph, expression)) {
                                // The runtime reads the discriminant from the
                                // current storage. Retain the read obligations
                                // and admit either tag on each evaluation.
                                var reads: std.ArrayList(effect_instruction.Instruction) = .empty;
                                defer reads.deinit(allocator);
                                try self.requirePlainValue(allocator, graph, expression, input, boundary.items, &snapshots, &locals, ports.items, &sites, &reads);
                                try appendInstructions(allocator, edge_arena.allocator(), &identity, reads.items, edge.destination, &row.transitions);
                                continue;
                            }
                            _ = try switchCoordinate(graph, expression, &locals, boundary.items);
                            break :blk identity.share();
                        },
                        .switch_case => |selection_case| blk: {
                            const selection = graph.switches.items[@intFromEnum(selection_case.selection)];
                            const arm = graph.switch_cases.items[@intFromEnum(selection_case.case)];
                            const owner = ownerSwitch(boundary.items, value_ports.items, graph, selection.expression);
                            const ty = graph.node(selection.expression).ty orelse return error.UnsupportedBody;
                            const variants = @import("../global/types.zig").variants(graph, ty) orelse return error.UnsupportedBody;
                            const variant = @intFromEnum(arm.variant) - variants.start;
                            const selected = graph.node(selection.expression).content;
                            const active = if (selected == .binding_use) variantTag(boundary.items, value_ports.items, selected.binding_use, variant) else null;
                            const property: ?Property = if (active) |predicate|
                                predicate
                            else
                                try choicePredicate(graph, selection.expression, &captured_results, &locals, boundary.items, ports.items);
                            const tag = if (active != null) true else try choiceTag(graph, ty, arm.variant);
                            const matched = edge.outcome == .matched;
                            if (matched) {
                                if (arm.payload_binding) |binding| {
                                    const moving = arm.payload_mode == .move;
                                    if (!moving and arm.payload_mode != .value) return error.UnsupportedBody;
                                    const payload_ty = graph.binding(binding).ty;
                                    const target = locals.get(binding) orelse return error.UnsupportedBody;
                                    var operations: std.ArrayList(effect_instruction.Instruction) = .empty;
                                    defer operations.deinit(allocator);
                                    if (property) |guard| try operations.append(allocator, guardInstruction(guard, tag));
                                    if (value_shape.transport(graph, payload_ty).carriesState()) {
                                        if (active == null or variantCount(graph, payload_ty) != 0) return error.UnsupportedBody;
                                        try self.transferValue(allocator, graph, boundary.items, &snapshots, binding, selection.expression, .{ .source = &.{.{ .variant = variant }} }, &sites, &operations);
                                    } else {
                                        if (valueFact(graph, payload_ty) != .initialization) return error.UnsupportedBody;
                                        try operations.append(allocator, booleanWrite(ports.items[target], true));
                                    }
                                    if (moving) {
                                        const choice = owner orelse return error.UnsupportedBody;
                                        const source = ownerPorts(choice.region);
                                        if (ownerRegion(boundary.items, value_ports.items, binding)) |region| {
                                            try operations.append(allocator, booleanWrite(ownerPorts(region)[1], true));
                                        } else if (value_shape.containsCustody(graph, payload_ty)) return error.UnsupportedBody;
                                        try clearOwner(allocator, &operations, source);
                                    } else if (value_shape.containsCustody(graph, payload_ty)) return error.UnsupportedBody;
                                    try appendInstructions(allocator, edge_arena.allocator(), &identity, operations.items, edge.destination, &row.transitions);
                                    continue;
                                }
                            }
                            break :blk if (property) |guard| try publishGuard(allocator, &identity, guard, tag == matched) else identity.share();
                        },
                    };
                    row.transitions.appendAssumeCapacity(.{ .effect = effect, .target = edge.destination });
                }
                const lowered_edges = try edge_arena.allocator().alloc(EffectSummary.FlowEdge, row.transitions.items.len);
                out.* = lowered_edges;
                for (row.transitions.items, lowered_edges) |*transition, *edge| {
                    edge.* = .{
                        .target = transition.target,
                        .effect = if (transition.effect) |*effect| effect else null,
                        .accesses = transition.accesses,
                        .call_transition = transition.call_transition,
                    };
                    if (transition.effect == null or transition.effect.?.has_normal_exit)
                        try pending.append(allocator, transition.target);
                }
            }
            var entry_operations: std.ArrayList(effect_instruction.Instruction) = .empty;
            defer entry_operations.deinit(allocator);
            for (ports.items[input_count..], input_count..) |property, coordinate| {
                // Inactive alternatives must publish a complete vacant region.
                // No output may depend on the caller's previous backing state.
                if (coordinate >= value_end and coordinate < backing_end) {
                    const action: effect_instruction.Action = switch (property.kind) {
                        .generation => .fresh,
                        .reference_origin, .generation_snapshot => .clear_observation,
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
                    .acquisition_receipt, .execution_receipt => try entry_operations.append(allocator, .{
                        .operation = .{ .property = .{ .target = property, .action = .clear_receipt } },
                    }),
                    .custody => if (Property.isLexicalRegion(property.region))
                        try entry_operations.append(allocator, clearStorageCustody(property.region)),
                    .value_generation => try entry_operations.append(allocator, .{ .operation = .{ .property = .{ .target = property, .action = .fresh } } }),
                    .value_occupied => try entry_operations.append(allocator, booleanWrite(property, false)),
                    .value_custody => try entry_operations.append(allocator, .{
                        .operation = .{ .property = .{ .target = property, .action = .clear_custody } },
                    }),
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
            for (result_places) |place| {
                const region = place.property.region;
                if (place.property.kind == .generation)
                    try entry_operations.appendSlice(allocator, &startLexicalStorage(region, true));
                try entry_operations.append(allocator, booleanWrite(.{ .region = region, .kind = .occupancy }, false));
                try appendAccessCheck(allocator, &sites, &post, null, DiagnosticSite.result_required_step, booleanCheck(region, .occupancy));
                if (place.property.kind == .generation) {
                    try requireObservationAccess(allocator, .current(region), null, .address, &sites, &post);
                    try post.append(allocator, .{ .operation = .{ .end_storage_lifetime = .{ .region = region, .cause = .scope } } });
                }
            }
            // All positions in the partition are now known occupied. Plain
            // result leaves publish that proof, including stores via a call.
            for (value_ports.items[0 .. value_end - input_count]) |leaf| {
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
                const terminal = edges.len - 1;
                exit_edge[0] = .{ .target = terminal, .accesses = post.items };
                edges[flow.normal_exit] = &exit_edge;
                break :blk terminal;
            } else flow.normal_exit;
            var entry_stream: effect_instruction.Instruction.Cursor = .{ .remaining = entry_operations.items };
            var entry_effect = try identity.publishOnInterface(allocator, &entry_stream);
            defer entry_effect.deinit(allocator);
            const entry = [_]EffectSummary.FlowEdge{.{ .effect = &entry_effect, .target = flow.entry }};
            edges[flow.blocks.len] = &entry;
            var effects = try EffectSummary.closeFlow(allocator, ports.items, edges, flow.blocks.len, exit);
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
                    if (port.property.kind == .execution_receipt and ingress != port.binding and !effect.exitHasNoReceipt(coordinate))
                        return error.UnsupportedExecution;
                    if (port.property.kind == .value_occupied and !effect.exitIsBooleanConstant(coordinate, false))
                        return error.UnsupportedBody;
                }
                for (value_ports.items[value_end - input_count .. place_start]) |leaf| {
                    if (leaf.property.kind != .occupancy) continue;
                    const coordinate = try propertyCoordinate(ports.items, leaf.property);
                    if (!effect.exitIsBooleanConstant(coordinate, false)) return error.UnsupportedBody;
                }
            }
            // Export a private region only through a returned owner that
            // observes it whenever custody survives. The address itself remains
            // copyable. The associated storage ports occur exactly once.
            var public_count = value_end;
            var outputs: std.ArrayList(FlowPublication.Port) = .empty;
            defer outputs.deinit(allocator);
            try outputs.appendSlice(allocator, value_ports.items[0 .. value_end - input_count]);
            while (public_count < backing_end) {
                const region = ports.items[public_count].region;
                const custody = for (ports.items[public_count..backing_end], public_count..) |property, index| {
                    if (property.region != region) return error.InvalidInterface;
                    if (property.kind == .custody) break index;
                } else return error.InvalidInterface;
                const owner = for (0..value_end) |observation| {
                    const leaf = if (observation < input_count) boundary.items[observation] else value_ports.items[observation - input_count];
                    if (leaf.property.kind != .reference_origin) continue;
                    // A borrowed slot can export fresh storage only as part of
                    // a replacement. A copied address is not an owning result.
                    const replacement = if (observation < input_count) field: {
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
                } else break;
                while (public_count < backing_end and ports.items[public_count].region == region) : (public_count += 1)
                    try outputs.append(allocator, .{ .binding = owner, .property = ports.items[public_count] });
            }
            const framed = try allocator.alloc(bool, boundary.items.len);
            defer allocator.free(framed);
            for (boundary.items, framed) |port, *slot|
                // Only a referent's temporary access snapshot is private.
                // Replacing a stored reference publishes its snapshot with its origin.
                slot.* = port.projections.len != 0 and port.property.kind == .generation_snapshot and !port.stored_observation;
            if (input_count != ports.items.len or std.mem.indexOfScalar(bool, framed, true) != null) {
                const projected = effects.projectBoundary(allocator, ports.items[0..public_count], input_count, framed) catch |err| switch (err) {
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
                try effects.retainInvocation(allocator, ports.items[0..public_count]);
            } else reduce: {
                for (boundary.items) |port| {
                    if (port.projections.len != 0 or port.property.kind == .reference_origin) break;
                } else break :reduce;
                var observed = try std.DynamicBitSetUnmanaged.initEmpty(allocator, public_count);
                defer observed.deinit(allocator);
                try effects.includeObservedPorts(allocator, &observed);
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
                if (kept == boundary.items.len) break :reduce;
                try retained.appendSlice(allocator, ports.items[input_count..public_count]);
                const reduced = try effects.projectUnusedInputs(allocator, retained.items);
                effects.deinit(allocator);
                effects = reduced;
                boundary.shrinkRetainingCapacity(kept);
            }
            const inputs = try boundary.toOwnedSlice(allocator);
            errdefer allocator.free(inputs);
            const published = try outputs.toOwnedSlice(allocator);
            errdefer allocator.free(published);
            return .{
                .effects = effects,
                .diagnostic_sites = try compactDiagnostics(allocator, effects.effects.items, sites.keys()),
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
        pub fn checkWorker(self: *Publisher, lend: *const FlowPublication, worker: *const FlowPublication, submit: ?struct {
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
            for (lend.inputs) |port| {
                if (port.property.kind != .pending_execution) continue;
                try grants.appendSlice(scratch, &try effect_instruction.Instruction.exclusiveLoan(port.property.region, receipt, .restore, mismatch));
            }
            var entry = try prior.thenAccessInstructions(allocator, grants.items);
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

        fn foreignFlow(self: *Publisher, signature: Graph.Function, input: []const Graph.GlobalBindingId, results: []const Graph.GlobalBindingId) !FlowPublication {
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
                if (!plainScalar(graph, graph.binding(binding).ty)) return error.UnsupportedForeign;
            }

            var ports: std.ArrayList(Property) = .empty;
            defer ports.deinit(allocator);
            try appendStoragePorts(allocator, &ports, 0);
            const inputs = try allocator.alloc(FlowPublication.Port, ports.items.len);
            errdefer allocator.free(inputs);
            for (inputs, ports.items) |*port, property|
                port.* = .{ .binding = input[input.len - 1], .property = property };
            const outputs = try allocator.alloc(FlowPublication.Port, results.len);
            errdefer allocator.free(outputs);

            var sites: Sites = .empty;
            defer sites.deinit(allocator);
            var operations: std.ArrayList(effect_instruction.Instruction) = .empty;
            defer operations.deinit(allocator);
            const source: ReferenceOperand = .{ .region = 0, .observation = .{ .region = 0, .kind = .generation_snapshot } };
            try requireLiveObservation(allocator, source, null, &sites, &operations);
            try appendAccessCheck(allocator, &sites, &operations, null, DiagnosticSite.read_occupancy_step, booleanCheck(0, .occupancy));
            try appendAccessCheck(allocator, &sites, &operations, null, DiagnosticSite.write_authority_step, booleanCheck(0, .authority));
            for (results, outputs) |binding, *port| {
                const property: Property = .{ .region = @intFromEnum(binding), .kind = .local_control };
                port.* = .{ .binding = binding, .property = property };
                try ports.append(allocator, property);
                try operations.append(allocator, booleanWrite(property, true));
            }
            return publishInstructions(allocator, ports.items, inputs, results, outputs, .init(allocator), sites.keys(), operations.items);
        }

        fn publishInstructions(allocator: std.mem.Allocator, ports: []const Property, inputs: []const FlowPublication.Port, results: []const Graph.GlobalBindingId, outputs: []const FlowPublication.Port, paths: std.heap.ArenaAllocator, sites: []const DiagnosticSite, operations: []const effect_instruction.Instruction) !FlowPublication {
            var identity = try EffectSummary.publishIdentity(allocator, ports);
            defer identity.deinit(allocator);
            var effect = try identity.thenAccessInstructions(allocator, operations);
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
                .operation = .{ .require_module_access = .{ .region = @intFromEnum(binding), .kind = if (write) .authority else .read_authority } },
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
            binding: Graph.GlobalBindingId,
            through: bool,
            deinit_fn: ?Graph.GlobalFunctionId,
            input: ?Site,
            self_field_index: u32 = 0,
            allow_untracked_complete: bool = false,
        };

        fn cleanupAt(graph: *const Graph.GlobalSemanticGraph, snapshots: *const Snapshots, site: Site) !?Cleanup {
            const node = graph.node(site).content;
            if (node == .auto_deinit_binding) {
                const plan = graph.auto_deinits.items[@intFromEnum(node.auto_deinit_binding)];
                return .{
                    .binding = plan.ownerBinding() orelse return error.UnsupportedCleanup,
                    .through = plan.storage == .projected and graph.node(plan.storage.projected.target).content != .binding_use,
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
            const operand = arguments[0].value;
            const place = try StorageOperand.selected(graph, snapshots, operand, null);
            const base = graph.node(switch (place) {
                .direct => |root| root,
                .indirect => |root| root,
            }).content;
            if (base != .binding_use) return error.UnsupportedCleanup;
            return .{ .binding = base.binding_use, .through = place == .indirect, .deinit_fn = call.callee, .input = call.input };
        }

        fn cleanupPublication(self: *Publisher, cleanup: Cleanup, failure_site: *DiagnosticSite) !?*const FlowPublication {
            const callee = cleanup.deinit_fn orelse return null;
            // A tracked whole owner is either complete or vacant. With a
            // destructor, field plans only run for partially occupied storage,
            // which whole-value transitions cannot produce.
            if (cleanup.self_field_index != 0 or cleanup.input == null) return null;
            const graph = self.graph;
            const function = graph.function(callee);
            if (function.input.len != 1 or function.output.len != 0 or function.safety_primitive != .none) return null;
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
            for (publication.inputs, 0..) |port, ordinal| {
                if (port.binding != receiver) return null;
                if (port.projections.len == 0) {
                    if (port.property.region != 0) return null;
                    continue;
                }
                // Consumption of the receiver grants no right to consume
                // or replace the referents of its fields.
                if (port.projections[0] != .dereference) return null;
                if (port.property.kind == .value_custody or port.property.kind == .value_generation or try isAddressPort(graph, port)) continue;
                if (port.stored_observation) continue;
                for (effects) |*effect| {
                    if (effect.has_normal_exit and !effect.exitPreservesEntry(ordinal)) return null;
                }
            }
            return publication;
        }

        fn capturedGeneration(graph: *const Graph.GlobalSemanticGraph, write: Site) !Property {
            return .{ .region = try privateBacking(graph, write), .kind = .generation_snapshot };
        }

        fn privateBacking(graph: *const Graph.GlobalSemanticGraph, site: Site) !u32 {
            return Property.lexicalRegion(std.math.cast(u31, graph.bindings.items.len + @as(usize, @intFromEnum(site))) orelse return error.GraphTooLarge);
        }

        fn appendBacking(allocator: std.mem.Allocator, ports: *std.ArrayList(Property), region: u32) !void {
            try appendStoragePorts(allocator, ports, region);
            try ports.appendSlice(allocator, &.{
                .{ .region = region, .kind = .acquisition_origin },
                .{ .region = region, .kind = .reference_origin },
            });
        }

        fn appendStoragePorts(allocator: std.mem.Allocator, ports: *std.ArrayList(Property), region: u32) !void {
            try ports.appendSlice(allocator, &semantics.regionPorts(region));
            for ([_]Property.Kind{ .generation_snapshot, .read_authority, .backing_valid }) |kind|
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

        fn booleanWrite(property: Property, value: bool) effect_instruction.Instruction {
            return .{ .operation = .{ .property = .{ .target = property, .action = .{ .set = value } } } };
        }

        // A contents boundary transports a borrowed value without
        // traversing the references stored inside it.
        const ReferenceBoundary = union(enum) { input, through: usize, contents, lend, result, local: enum { stable, movable } };

        fn ownerRecordLiteral(graph: *const Graph.GlobalSemanticGraph, ty: Graph.GlobalTypeId, initializer: Site) bool {
            const literal = graph.node(initializer).content;
            if (literal != .struct_value_literal) return false;
            const fields = value_shape.describe(graph, ty).literalFields() orelse return false;
            if (fields.len != literal.struct_value_literal.fields.len or !value_shape.independentFields(graph, ty)) return false;
            for (graph.fields.items[fields.start..][0..fields.len]) |field| {
                const part = value_shape.transport(graph, field.ty);
                if (!part.copyable and !part.movesOwner()) return false;
            }
            return true;
        }

        // A subtree loses its contents and field versions together.
        // References stored inside it do not own their referents.
        fn retireSubtree(allocator: std.mem.Allocator, inputs: []const FlowPublication.Port, values: []const FlowPublication.Port, binding: Graph.GlobalBindingId, prefix: []const Projection, operations: *std.ArrayList(effect_instruction.Instruction)) !void {
            for ([_][]const FlowPublication.Port{ inputs, values }) |layout| {
                for (layout) |port| {
                    if (port.binding != binding or port.projections.len == 0 or port.projections.len < prefix.len or
                        !FlowPublication.sameProjectionPath(prefix, port.projections[0..prefix.len])) continue;
                    switch (port.property.kind) {
                        .reference_origin => for (referencePorts(port.property.region)[0..2]) |property| {
                            try operations.append(allocator, .{ .operation = .{ .property = .{ .target = property, .action = .clear_observation } } });
                        },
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
            // The structural custody path still needs its position proof.
            try operations.append(allocator, .{ .operation = .{ .access_observation = .{
                .origin = .{ .region = slot.region, .kind = .reference_origin },
                .use = .{ .observe = .{
                    .generation = fieldVersion(slot.region),
                    .backing = null,
                    .temporal = try recordDiagnostic(allocator, sites, site, DiagnosticSite.read_generation_step),
                } },
            } } });
            try appendAccessCheck(allocator, sites, operations, site, DiagnosticSite.read_generation_step, .{
                .target = .{ .region = slot.region, .kind = .reference_origin },
                .other = fieldVersion(field.region),
                .action = .require_location,
            });
        }

        fn fieldVersion(region: u32) Property {
            return .{ .region = region, .kind = .value_generation };
        }

        // A payload shares custody with its choice. A field within that
        // payload has its own obligation and keeps the variant in its path.
        fn custodyPath(path: []const Projection) []const Projection {
            var end = path.len;
            while (end != 0 and path[end - 1] == .variant) end -= 1;
            return path[0..end];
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
        fn reflectProjection(allocator: std.mem.Allocator, graph: *const Graph.GlobalSemanticGraph, layout: []const FlowPublication.Port, leaf: FlowPublication.Port, operations: *std.ArrayList(effect_instruction.Instruction)) !void {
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

        fn transferPlaces(graph: *const Graph.GlobalSemanticGraph, allocator: std.mem.Allocator, layout: []const FlowPublication.Port, source: Graph.GlobalBindingId, destination: Graph.GlobalBindingId, operations: *std.ArrayList(effect_instruction.Instruction)) !void {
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
            try moveContents(allocator, layout, source, layout, destination, &.{}, .{
                .source = @enumFromInt(semantics.source_occupancy_step),
                .destination = @enumFromInt(semantics.destination_occupancy_step),
            }, operations);
        }

        // The enclosing move handles root occupancy, authority and generation.
        // Transfer only the contents below it. A reference moves its snapshot,
        // never the state of the storage it observes.
        fn moveContents(
            allocator: std.mem.Allocator,
            inputs: []const FlowPublication.Port,
            source: Graph.GlobalBindingId,
            outputs: []const FlowPublication.Port,
            destination: Graph.GlobalBindingId,
            prefix: []const Projection,
            diagnostics: struct { source: DiagnosticId, destination: DiagnosticId },
            operations: *std.ArrayList(effect_instruction.Instruction),
        ) !void {
            var path: std.ArrayList(Projection) = .empty;
            defer path.deinit(allocator);
            try path.appendSlice(allocator, prefix);
            for (inputs) |port| {
                if (port.binding != source or port.projections.len == 0) continue;
                path.shrinkRetainingCapacity(prefix.len);
                try path.appendSlice(allocator, port.projections);
                const property = port.property;
                if (property.kind == .reference_origin) {
                    const target = findValuePort(outputs, destination, path.items, .reference_origin) orelse return error.UnsupportedProjection;
                    if (!target.stored_observation) return error.UnsupportedProjection;
                    try operations.append(allocator, .{ .operation = .{ .observe = .{
                        .source = .stored(property.region),
                        .destination = target.property.region,
                        .mode = .move,
                    } } });
                    continue;
                }
                switch (property.kind) {
                    // Versions belong to places. They change with the custody
                    // transfer even when private versions have no public port.
                    .value_generation => continue,
                    .value_custody => {
                        const target = findValuePort(outputs, destination, path.items, .value_custody) orelse return error.UnsupportedProjection;
                        try operations.appendSlice(allocator, &.{
                            .{ .operation = .{ .property = .{ .target = property, .action = .{ .require_available = true } } }, .diagnostic = diagnostics.source },
                            .{ .operation = .{ .property = .{ .target = target.property, .source = property, .action = .move_linear } }, .diagnostic = diagnostics.destination },
                            .{ .operation = .{ .property = .{ .target = fieldVersion(property.region), .action = .fresh } } },
                            .{ .operation = .{ .property = .{ .target = fieldVersion(target.property.region), .action = .fresh } } },
                        });
                    },
                    .generation_snapshot, .backing_valid, .generation, .authority, .read_authority, .occupancy, .custody => {
                        if (findValuePort(inputs, source, port.projections, .reference_origin) == null) return error.UnsupportedProjection;
                    },
                    else => return error.UnsupportedProjection,
                }
            }
        }

        fn variantTag(inputs: []const FlowPublication.Port, values: []const FlowPublication.Port, binding: Graph.GlobalBindingId, variant: u32) ?Property {
            for ([_][]const FlowPublication.Port{ inputs, values }) |layout| {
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

        fn ownerSwitch(inputs: []const FlowPublication.Port, values: []const FlowPublication.Port, graph: *const Graph.GlobalSemanticGraph, expression: Site) ?struct { region: u32, binding: Graph.GlobalBindingId } {
            const node = graph.node(expression);
            if (node.content != .binding_use or variantCount(graph, node.ty orelse return null) == 0) return null;
            const binding = node.content.binding_use;
            return .{ .region = ownerRegion(inputs, values, binding) orelse return null, .binding = binding };
        }

        fn appendVariantPorts(
            allocator: std.mem.Allocator,
            binding: Graph.GlobalBindingId,
            paths: std.mem.Allocator,
            prefix: []const Projection,
            variant_count: u32,
            next_region: *usize,
            ports: *std.ArrayList(Property),
            values: *std.ArrayList(FlowPublication.Port),
        ) !void {
            // Each coordinate is the predicate that its variant is active.
            // A well-formed incoming Choice has exactly one active variant.
            for (0..variant_count) |variant| {
                const tag_region = std.math.cast(u32, next_region.*) orelse return error.GraphTooLarge;
                next_region.* += 1;
                const property: Property = .{ .region = tag_region, .kind = .variant_tag };
                const path = try paths.alloc(Projection, prefix.len + 1);
                @memcpy(path[0..prefix.len], prefix);
                path[prefix.len] = .{ .variant = @intCast(variant) };
                try ports.append(allocator, property);
                try values.append(allocator, .{ .binding = binding, .property = property, .projections = path });
            }
        }

        fn ownerRegion(inputs: []const FlowPublication.Port, values: []const FlowPublication.Port, binding: Graph.GlobalBindingId) ?u32 {
            for ([_][]const FlowPublication.Port{ inputs, values }) |layout| {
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
            via: ?ReferenceOperand = null,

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
                const root = FlowPublication.Port.placeRoot(snapshots.aggregate_ports, view.region) orelse return null;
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

            fn take(place: Place, allocator: std.mem.Allocator, graph: *const Graph.GlobalSemanticGraph, boundary: []const FlowPublication.Port, values: []const FlowPublication.Port, site: Site, sites: *Sites, operations: *std.ArrayList(effect_instruction.Instruction)) !u32 {
                const region = ownerRegion(boundary, values, place.binding) orelse return error.UnsupportedBody;
                if (place.via) |view| {
                    if (view.region != region) return error.UnsupportedProjection;
                    try requireLiveObservation(allocator, view, site, sites, operations);
                }
                try requireOwner(allocator, graph, boundary, values, place.binding, region, &.{}, site, .move, sites, operations);
                return region;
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
            binding: Graph.GlobalBindingId,
            ty: Graph.GlobalTypeId,
            next_region: *usize,
            ports: *std.ArrayList(Property),
            boundary: *std.ArrayList(FlowPublication.Port),
            side: ReferenceBoundary,
        ) !void {
            const Layout = struct {
                graph: *const Graph.GlobalSemanticGraph,
                allocator: std.mem.Allocator,
                paths: std.mem.Allocator,
                binding: Graph.GlobalBindingId,
                next_region: *usize,
                ports: *std.ArrayList(Property),
                boundary: *std.ArrayList(FlowPublication.Port),
                whole_owner: bool,
                side: ReferenceBoundary,
                owned_field: bool = false,

                fn borrowed(self: @This()) bool {
                    return self.side == .through or self.side == .contents or self.side == .lend;
                }

                fn project(self: @This(), path: []const Projection) ![]const Projection {
                    const depth: usize = switch (self.side) {
                        .input, .result, .local => 0,
                        .contents, .lend => 1,
                        .through => |count| count,
                    };
                    const projections = try self.paths.alloc(Projection, path.len + depth);
                    @memset(projections[0..depth], .dereference);
                    @memcpy(projections[depth..], path);
                    return projections;
                }

                pub fn visit(self: *@This(), leaf_ty: Graph.GlobalTypeId, shape: value_shape.Shape, path: []const Projection) !bool {
                    const leaf = value_shape.Value.fromType(self.graph, leaf_ty);
                    if (self.side == .lend) {
                        // Only unconditional exclusive leaves have a restoration
                        // rule. Plain subtrees need no individual coordinates.
                        if (shape == .reference) {
                            if (shape.reference.mutability != .read_write or !value_shape.isPlainExecutionStorage(self.graph, shape.reference.child))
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
                            const region = std.math.cast(u31, self.next_region.*) orelse return error.GraphTooLarge;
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
                        const region = std.math.cast(u31, self.next_region.*) orelse return error.GraphTooLarge;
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
                    // The marker bytes are runtime state. The transferable
                    // permission is a separate linear leaf, even inside a record.
                    if (shape == .record and self.whole_owner and @import("../global/types.zig").isExecutionReceiptType(self.graph, leaf_ty)) {
                        if (self.borrowed()) return error.UnsupportedExecution;
                        try appendReceiptPort(.execution_receipt, self.allocator, self.paths, self.binding, path, self.next_region, self.ports, self.boundary);
                        return false;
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
                    const region = std.math.cast(u31, self.next_region.*) orelse return error.GraphTooLarge;
                    self.next_region.* += 1;
                    const projections = try self.project(path);
                    if (plain) {
                        const property: Property = .{ .region = region, .kind = .local_control };
                        try self.ports.append(self.allocator, property);
                        try self.boundary.append(self.allocator, .{ .binding = self.binding, .property = property, .projections = projections });
                        return false;
                    }
                    // A movable private field has its own occupancy. Its
                    // referent can remain live after this slot is consumed.
                    if (self.side == .local and self.side.local == .movable) {
                        const occupied: Property = .{ .region = region, .kind = .value_occupied };
                        try self.ports.append(self.allocator, occupied);
                        try self.boundary.append(self.allocator, .{ .binding = self.binding, .property = occupied, .projections = projections });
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
                    else if (self.side == .result or self.side == .local or (shape != .reference and !self.borrowed()))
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

        /// A nested call can reuse its argument's observation when its
        /// published effect proves forwarding with no checks or state changes.
        fn forwardedObservationOperand(self: *Publisher, root: Site) !Site {
            const graph = self.graph;
            var site = root;
            while (true) {
                const ty = graph.node(site).ty orelse return site;
                if (value_shape.describe(graph, ty) != .reference) return site;
                const projection = callProjection(graph, site);
                const node = graph.node(projection.site).content;
                if (projection.index != 0 or node != .function_call or node.function_call.callee_value != null) return site;
                const call = node.function_call;
                if (referenceCopyOperand(graph, call)) |operand| {
                    site = operand;
                    continue;
                }
                const function = graph.function(call.callee);
                if (function.safety_primitive != .none or function.flags.is_once or function.flags.is_c_abi or
                    function.input.len != 1 or function.output.len != 1) return site;
                const summary = try self.inferFlow(call.callee);
                if (summary.effects.effects.items.len != 1) return site;
                const effect = &summary.effects.effects.items[0];
                if (!effect.has_normal_exit or effect.checks.items.len != 0) return site;
                for (summary.inputs, 0..) |_, port| {
                    if (!effect.exitForwardsEntry(port)) return site;
                }
                const input = graph.binding_refs.items[function.input_bindings.start];
                if (!summary.provesExactReference(summary.results[0], input)) return site;
                const arguments = try selectedCallArguments(graph, call.input, function.input);
                site = arguments[0].value;
            }
        }

        fn evaluateOwner(
            self: *Publisher,
            allocator: std.mem.Allocator,
            graph: *const Graph.GlobalSemanticGraph,
            root: Site,
            destination: Graph.GlobalBindingId,
            inputs: []const Graph.GlobalBindingId,
            boundary: []const FlowPublication.Port,
            snapshots: *const Snapshots,
            locals: *const std.AutoHashMapUnmanaged(Graph.GlobalBindingId, u32),
            ports: []const Property,
            sites: *Sites,
            operations: *std.ArrayList(effect_instruction.Instruction),
        ) !void {
            // Evaluate in source order. Consume occupancy immediately so a
            // later operand cannot reuse a move. Its terms stay available to
            // the structural transfer until the destination is committed.
            var postconditions: std.ArrayList(effect_instruction.Instruction) = .empty;
            defer postconditions.deinit(allocator);
            var pending: std.ArrayList(Site) = .empty;
            defer pending.deinit(allocator);
            try pending.append(allocator, root);
            while (pending.pop()) |value| {
                const child = graph.node(value);
                const ty = child.ty orelse return error.UnsupportedBody;
                if (value_shape.containsCustody(graph, ty)) {
                    if (child.content == .move_value) {
                        const place = try Place.moved(graph, snapshots, value);
                        if (place.binding == destination) return error.UnsupportedBody;
                        const region = try place.take(allocator, graph, boundary, snapshots.aggregate_ports, value, sites, operations);
                        try vacate(allocator, operations, ownerPorts(region)[1]);
                        // Receipts are sparse. A missing destination port must
                        // never strand a live capability in the moved source.
                        for ([_][]const FlowPublication.Port{ boundary, snapshots.aggregate_ports }) |layout| {
                            for (layout) |port| {
                                if (port.binding != place.binding or !port.property.kind.isReceipt()) continue;
                                try appendAccessCheck(allocator, sites, &postconditions, value, DiagnosticSite.receipt_vacancy_step, .{
                                    .target = port.property,
                                    .action = .{ .require_available = false },
                                });
                            }
                        }
                        continue;
                    }
                    if (child.content == .choice_literal) {
                        if (value != root) return error.UnsupportedBody;
                        if (child.content.choice_literal.payload) |payload| try pending.append(allocator, payload);
                        continue;
                    }
                    if (ownerRecordLiteral(graph, ty, value)) {
                        const fields = child.content.struct_value_literal.fields;
                        var remaining = fields.len;
                        while (remaining != 0) {
                            remaining -= 1;
                            try pending.append(allocator, graph.value_fields.items[fields.start + remaining].value);
                        }
                        continue;
                    }
                    try self.lowerClosedCall(allocator, graph, value, inputs, boundary, snapshots, locals, ports, sites, operations);
                    continue;
                }
                try self.lowerArgument(allocator, graph, value, inputs, boundary, snapshots, locals, ports, sites, operations);
            }
            try self.transferValue(allocator, graph, boundary, snapshots, destination, root, .{ .subtree = &.{} }, sites, operations);
            try operations.appendSlice(allocator, postconditions.items);
        }

        fn lowerArgument(
            self: *Publisher,
            allocator: std.mem.Allocator,
            graph: *const Graph.GlobalSemanticGraph,
            root: Site,
            inputs: []const Graph.GlobalBindingId,
            boundary: []const FlowPublication.Port,
            snapshots: *const Snapshots,
            locals: *const std.AutoHashMapUnmanaged(Graph.GlobalBindingId, u32),
            ports: []const Property,
            sites: *Sites,
            reads: *std.ArrayList(effect_instruction.Instruction),
        ) anyerror!void {
            const expression = try self.forwardedObservationOperand(root);
            const operand = graph.node(expression);
            const ty = operand.ty orelse return error.UnsupportedBody;
            if (operand.content == .move_value and value_shape.transport(graph, ty).copiesObservations()) {
                try accessValue(allocator, graph, boundary, snapshots, operand.content.move_value, .take, sites, reads);
                return;
            }
            const fact = valueFact(graph, ty);
            if (fact == .initialization or (fact == .choice_tag and operand.content == .choice_literal))
                return self.requirePlainValue(allocator, graph, expression, inputs, boundary, snapshots, locals, ports, sites, reads);
            const projection = callProjection(graph, expression);
            if (graph.node(projection.site).content == .function_call)
                return self.lowerClosedCall(allocator, graph, expression, inputs, boundary, snapshots, locals, ports, sites, reads);
            switch (operand.content) {
                .binding_use => try accessValue(allocator, graph, boundary, snapshots, expression, .read, sites, reads),
                .bool_literal, .int_literal, .float_literal, .char_literal => {},
                .address_of => {
                    const reference = try resolveStoredObservation(graph, allocator, boundary, snapshots, expression, &.{}, false) orelse return error.UnsupportedStorageEstablishment;
                    if (reference.observation.kind == .generation) {
                        // Taking an address requires live backing. Only the
                        // destination of the value receives a snapshot.
                        try appendAccessCheck(allocator, sites, reads, expression, DiagnosticSite.read_backing_step, semantics.requireLiveBacking(reference.region));
                    } else {
                        try requireObservationAccess(allocator, reference, expression, .address, sites, reads);
                    }
                },
                .dereference, .struct_field_access => {
                    if (!value_shape.Value.fromType(graph, ty).observesStorage()) {
                        const base = graph.node(try peelFields(graph, expression, null));
                        if ((base.content != .binding_use and base.content != .dereference) or
                            !value_shape.transport(graph, base.ty orelse return error.UnsupportedBody).copiesObservations() or !value_shape.transport(graph, ty).copiesObservations())
                            return error.UnsupportedBody;
                        // Loading the envelope checks its place. Only selecting
                        // an active payload can demand the stored observation.
                        return accessValue(allocator, graph, boundary, snapshots, expression, .read, sites, reads);
                    }
                    _ = try resolveReadReference(graph, allocator, boundary, snapshots, expression, sites, reads);
                },
                .choice_literal => |literal| {
                    if (value_shape.containsCustody(graph, ty)) return error.UnsupportedBody;
                    if (literal.payload) |payload| try self.lowerArgument(allocator, graph, payload, inputs, boundary, snapshots, locals, ports, sites, reads);
                },
                .struct_value_literal => |record| {
                    const fields = value_shape.describe(graph, ty).literalFields() orelse return error.UnsupportedBody;
                    if (fields.len != record.fields.len or
                        value_shape.containsCustody(graph, ty))
                        return error.UnsupportedBody;
                    for (graph.value_fields.items[record.fields.start..][0..record.fields.len]) |field|
                        try self.lowerArgument(allocator, graph, field.value, inputs, boundary, snapshots, locals, ports, sites, reads);
                },
                // A computed scalar passed as data needs its operand checks.
                // Its truth value only matters when it controls a branch.
                else => try self.requirePlainValue(allocator, graph, expression, inputs, boundary, snapshots, locals, ports, sites, reads),
            }
        }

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

        fn findValuePort(values: []const FlowPublication.Port, binding: Graph.GlobalBindingId, path: []const Projection, kind: Property.Kind) ?FlowPublication.Port {
            for (values) |port| {
                if (port.binding != binding or !FlowPublication.sameProjectionPath(port.projections, path)) continue;
                if (port.property.kind == kind) return port;
                // Only a lexical owner carries its value in the root storage
                // ports. A projected place has its own independent occupancy.
                if (path.len == 0 and Property.isLexicalRegion(port.property.region) and port.property.kind.valueKind() == kind) return port;
            }
            return null;
        }

        fn lexicalOwner(binding: Graph.GlobalBindingId) !u32 {
            return Property.lexicalRegion(std.math.cast(u31, @intFromEnum(binding)) orelse return error.GraphTooLarge);
        }

        fn ownerBorrow(graph: *const Graph.GlobalSemanticGraph, snapshots: *const Snapshots, inputs: []const FlowPublication.Port, argument: Site) ?ReferenceOperand {
            const place = Place.indirect(graph, snapshots, argument) orelse return null;
            const owner = ownerRegion(inputs, snapshots.aggregate_ports, place.binding) orelse return null;
            if (place.via) |view| return if (view.region == owner) view else null;
            return .current(lexicalOwner(place.binding) catch return null);
        }

        // A lexical region implies separation. Keep an exposed subtree
        // whole. A parent and its child must never receive separate,
        // disjoint identities.
        const ResultLayout = struct {
            allocator: std.mem.Allocator,
            paths: std.mem.Allocator,
            binding: Graph.GlobalBindingId,
            exposed: []const []const Projection,
            base: usize,
            start: usize,
            ports: *std.ArrayList(Property),
            values: *std.ArrayList(FlowPublication.Port),

            pub fn visit(self: @This(), _: Graph.GlobalTypeId, shape: value_shape.Shape, path: []const Projection) !bool {
                var exposed = false;
                var split = false;
                for (self.exposed) |selection| {
                    if (selection.len < path.len or !FlowPublication.sameProjectionPath(selection[0..path.len], path)) continue;
                    if (selection.len == path.len) exposed = true else split = true;
                }
                if (split) {
                    if (exposed or shape != .record) return error.UnsupportedProjection;
                    return true;
                }
                // Without a borrow, only definite initialization matters.
                // Keep one bit per independently assignable leaf. A single
                // write to a parent commits all the leaves it covers.
                if (!exposed and shape == .record and shape.record.len != 0) return true;
                const ordinal = self.base + (self.values.items.len - self.start);
                const region = Property.lexicalRegion(std.math.cast(u31, ordinal) orelse return error.GraphTooLarge);
                const property: Property = .{ .region = region, .kind = if (exposed) .generation else .occupancy };
                if (exposed) try appendStoragePorts(self.allocator, self.ports, region) else try self.ports.append(self.allocator, property);
                try self.values.append(self.allocator, .{
                    .binding = self.binding,
                    .projections = try self.paths.dupe(Projection, path),
                    .property = property,
                });
                return false;
            }
        };

        fn coveringPlace(layout: []const FlowPublication.Port, binding: Graph.GlobalBindingId, path: []const Projection) ?Property {
            for (layout) |port| {
                if (port.binding != binding or !port.privatePosition() or port.projections.len > path.len) continue;
                if (FlowPublication.sameProjectionPath(path[0..port.projections.len], port.projections)) return port.property;
            }
            return null;
        }

        fn plainOccupancy(layout: []const FlowPublication.Port, binding: Graph.GlobalBindingId, path: []const Projection) ?Property {
            if (coveringPlace(layout, binding, path)) |property| return property;
            return (findValuePort(layout, binding, path, .local_control) orelse return null).property;
        }

        fn readPosition(allocator: std.mem.Allocator, position: Property, site: Site, sites: *Sites, operations: *std.ArrayList(effect_instruction.Instruction)) !void {
            if (position.kind == .generation)
                return requireObservationAccess(allocator, .current(position.region), site, .{ .value = false }, sites, operations);
            try appendAccessCheck(allocator, sites, operations, site, DiagnosticSite.read_occupancy_step, booleanCheck(position.region, position.kind));
        }

        fn projectedPlace(graph: *const Graph.GlobalSemanticGraph, allocator: std.mem.Allocator, snapshots: *const Snapshots, target: Site) !?ReferenceOperand {
            var path: std.ArrayList(Projection) = .empty;
            defer path.deinit(allocator);
            const binding = try structuralPlace(graph, allocator, target, &.{}, &path) orelse return null;
            const port = findValuePort(snapshots.aggregate_ports, binding, path.items, .generation) orelse return null;
            if (!Property.isLexicalRegion(port.property.region)) return null;
            return .{ .region = port.property.region, .observation = port.property };
        }

        fn resolveArgumentReference(graph: *const Graph.GlobalSemanticGraph, allocator: std.mem.Allocator, boundary: []const FlowPublication.Port, snapshots: *const Snapshots, argument: Site, formal: FlowPublication.Port, borrow: ?ReferenceOperand) !ReferenceOperand {
            if (borrow) |reference| if (formal.projections.len == 0) return reference;
            if (formal.projections.len == 0 and graph.node(argument).content == .address_of and
                graph.node(graph.node(argument).content.address_of).content == .struct_field_access)
            {
                if (try projectedPlace(graph, allocator, snapshots, graph.node(argument).content.address_of)) |place| return place;
                const pointer = value_shape.describe(graph, graph.node(argument).ty orelse return error.UnsupportedBody);
                if (pointer != .reference) return error.UnsupportedBody;
                return resolveReference(graph, allocator, boundary, snapshots, try borrowFootprint(graph, argument, pointer.reference.mutability), &.{});
            }
            const operand = graph.node(argument).content;
            const moved = operand == .move_value;
            // lowerArgument already checked the enclosing owner's occupancy
            // before loading a field. Binding its ports must not load it again.
            return resolveReferenceValue(graph, allocator, boundary, snapshots, argument, formal.projections, moved or borrow != null or operand == .struct_field_access);
        }

        fn resolveReference(graph: *const Graph.GlobalSemanticGraph, allocator: std.mem.Allocator, boundary: []const FlowPublication.Port, snapshots: *const Snapshots, expression: Site, fields: []const Projection) !ReferenceOperand {
            return resolveReferenceValue(graph, allocator, boundary, snapshots, expression, fields, false);
        }

        fn resolveReferenceValue(graph: *const Graph.GlobalSemanticGraph, allocator: std.mem.Allocator, boundary: []const FlowPublication.Port, snapshots: *const Snapshots, expression: Site, fields: []const Projection, owner_checked: bool) !ReferenceOperand {
            const reference = try resolveStoredObservation(graph, allocator, boundary, snapshots, expression, fields, owner_checked) orelse return error.UnsupportedStorageEstablishment;
            // Whole-place operations cannot substitute the containing region.
            if (reference.projection != null) return error.UnsupportedBody;
            return reference;
        }

        fn storedReference(boundary: []const FlowPublication.Port, snapshots: *const Snapshots, binding: Graph.GlobalBindingId, path: []const Projection) ?ReferenceOperand {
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

        // A physical address literal initializes bytes but carries no proof
        // of a live region. Copies must preserve that absence and overwrite
        // any old evidence. Only transport can accept an absent observation.
        fn resolveStoredObservation(graph: *const Graph.GlobalSemanticGraph, allocator: std.mem.Allocator, boundary: []const FlowPublication.Port, snapshots: *const Snapshots, expression: Site, fields: []const Projection, owner_checked: bool) !?ReferenceOperand {
            var reverse: std.ArrayList(Projection) = .empty;
            defer reverse.deinit(allocator);
            var current = expression;
            // Formal and expression projections form one path to the leaf.
            try reverse.appendSlice(allocator, fields);
            std.mem.reverse(Projection, reverse.items);
            while (true) switch (graph.node(current).content) {
                .address_of => |target| {
                    // A callee's first dereference of an explicit address
                    // selects the caller's place. Remaining projections
                    // select its stored value, preserving its own snapshot.
                    if (reverse.pop()) |step| {
                        if (step != .dereference) return error.UnsupportedBody;
                        current = target;
                        continue;
                    }
                    const base = try borrowRoot(graph, current, null, .{ .allocator = allocator, .reverse = &reverse });
                    if (base != current) {
                        const operand = graph.node(base).content;
                        if (operand != .binding_use) return error.UnsupportedBody;
                        // A projection must be rooted at an actual storage port.
                        // A snapshot alone cannot identify its container.
                        const parent = findValuePort(boundary, operand.binding_use, &.{}, .generation) orelse return error.UnsupportedBody;
                        var root: ReferenceOperand = .{
                            .region = parent.property.region,
                            .observation = snapshot(snapshots, operand.binding_use, parent.property.region),
                        };
                        if (reverse.items.len == 0) return root;
                        var selection: Snapshots.Selection = .{ .base = base, .reverse = reverse.items, .source = root };
                        selection.resolveOwner(boundary);
                        const field = selection.owner orelse return error.UnsupportedBody;
                        // A containing field is a lifetime bound, not the identity
                        // of an arbitrary subobject beneath it.
                        if (field.depth != reverse.items.len) return error.UnsupportedBody;
                        // This pair captures one independently versioned field.
                        // A nested owner also needs every overlapping custody path.
                        std.mem.reverse(Projection, reverse.items);
                        const ty = value_shape.projectedType(graph, graph.binding(operand.binding_use).ty, .dereference) orelse return error.UnsupportedProjection;
                        for (boundary) |other| {
                            if (other.binding != operand.binding_use or other.property.kind != .value_generation or other.property.region == field.region) continue;
                            if (try pathsMayOverlap(graph, ty, reverse.items, other.projections[1..])) return error.UnsupportedProjection;
                        }
                        root.projection = fieldVersion(field.region);
                        return root;
                    }
                    const place = graph.node(target).content;
                    if (place != .binding_use) return error.UnsupportedBody;
                    if (ownerBorrow(graph, snapshots, boundary, current)) |owner| return owner;
                    const region = lexicalBindingRegion(snapshots, place.binding_use) orelse return error.UnsupportedBody;
                    return .{ .region = region, .observation = .{ .region = region, .kind = .generation } };
                },
                .dereference => |load| {
                    try reverse.append(allocator, .dereference);
                    current = load.pointer;
                },
                .struct_field_access => {
                    current = try peelFields(graph, current, .{ .allocator = allocator, .reverse = &reverse });
                },
                .function_call => |call| {
                    if (reverse.items.len != 0 or call.callee_value != null) return error.UnsupportedBody;
                    current = referenceCopyOperand(graph, call) orelse return error.UnsupportedBody;
                },
                .move_value => |source| {
                    // Evaluation has already consumed the source. A move
                    // preserves the path to its stored observations. Only
                    // taking through a pointer changes the base place.
                    if (!owner_checked) return error.UnsupportedBody;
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
                    if (!owner_checked and value_shape.transport(graph, graph.binding(binding).ty).movesOwner()) return error.UnsupportedBody;

                    std.mem.reverse(Projection, reverse.items);
                    if (storedReference(boundary, snapshots, binding, reverse.items)) |reference| return reference;
                    std.mem.reverse(Projection, reverse.items);
                    if (reverse.items.len != 0) {
                        if (value_shape.describe(graph, graph.binding(binding).ty) != .virtual or
                            reverse.items[reverse.items.len - 1] != .dereference or !snapshots.coordinates.contains(binding))
                            return error.UnsupportedBody;
                        const initializer = graph.binding(binding).initialization orelse return error.UnsupportedVirtual;
                        current = switch (graph.node(initializer).content) {
                            .virtualize => |id| place: {
                                const receiver = graph.virtualizes.items[@intFromEnum(id)].value;
                                const pointer = graph.node(receiver).content;
                                if (pointer != .address_of or graph.node(pointer.address_of).content != .binding_use) return error.UnsupportedVirtual;
                                break :place receiver;
                            },
                            .binding_use => initializer,
                            else => return error.UnsupportedVirtual,
                        };
                        continue;
                    }
                    const slot = snapshots.coordinates.get(binding) orelse return error.UnsupportedBody;
                    if (Property.isLexicalRegion(slot.region)) return error.UnsupportedBody;
                    if (slot.selection) |selection| {
                        if (selection.reverse.len != 0) return error.UnsupportedProjection;
                        return try slot.observed();
                    }
                    return ReferenceOperand.stored(slot.region);
                },
                else => return error.UnsupportedBody,
            };
        }

        fn referenceCopyOperand(graph: *const Graph.GlobalSemanticGraph, call: @FieldType(Graph.Node.Content, "function_call")) ?Site {
            if (call.callee_value != null) return null;
            const function = graph.function(call.callee);
            const registry = @import("../primitives/registry.zig");
            const transfer = registry.forPrimitive(function.safety_primitive);
            const accesses = registry.memoryAccesses(function.safety_primitive) orelse return null;
            if ((transfer.value != .reference_copy and transfer.value != .reference_view) or transfer.required_live_inputs.len != 0 or accesses.len != 0 or
                !registry.preservesReferenceStorage(graph, function)) return null;
            const arguments = selectedCallArguments(graph, call.input, function.input) catch return null;
            return if (arguments.len == 1) arguments[0].value else null;
        }

        fn referenceCopyBinding(graph: *const Graph.GlobalSemanticGraph, value: Site) ?Graph.GlobalBindingId {
            const projection = callProjection(graph, value);
            if (projection.index != 0) return null;
            const node = graph.node(projection.site).content;
            if (node != .function_call) return null;
            const operand = referenceCopyOperand(graph, node.function_call) orelse return null;
            return relocation.forwardedBinding(graph, operand) catch null;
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

        fn publishGuard(allocator: std.mem.Allocator, identity: *const EffectSummary, property: Property, expected: bool) !EffectSummary {
            var guard: effect_instruction.Instruction.Cursor = .{ .remaining = &.{guardInstruction(property, expected)} };
            return identity.publishOnInterface(allocator, &guard);
        }

        fn guardInstruction(property: Property, expected: bool) effect_instruction.Instruction {
            return .{ .operation = .{ .property = .{ .target = property, .action = .{ .require = expected } } } };
        }

        fn plainProjectedChoice(graph: *const Graph.GlobalSemanticGraph, expression: Site) bool {
            const node = graph.node(expression);
            return node.content == .struct_field_access and valueFact(graph, node.ty orelse return false) == .choice_tag;
        }

        fn choicePredicate(graph: *const Graph.GlobalSemanticGraph, expression: Site, captures: *const std.AutoHashMapUnmanaged(Site, u32), locals: *const std.AutoHashMapUnmanaged(Graph.GlobalBindingId, u32), inputs: []const FlowPublication.Port, ports: []const Property) !?Property {
            if (captures.get(expression)) |coordinate| return ports[coordinate];
            if (plainProjectedChoice(graph, expression)) return null;
            return ports[try switchCoordinate(graph, expression, locals, inputs)];
        }

        // Reading a lexical tag has no intervening effects between tests
        // in the unmatched chain. Other scrutinees need a captured value.
        fn switchCoordinate(graph: *const Graph.GlobalSemanticGraph, expression: Site, locals: *const std.AutoHashMapUnmanaged(Graph.GlobalBindingId, u32), inputs: []const FlowPublication.Port) !u32 {
            const node = graph.node(expression);
            const ty = node.ty orelse return error.UnsupportedBody;
            if (node.content != .binding_use or valueFact(graph, ty) != .choice_tag) return error.UnsupportedBody;
            return choiceCoordinate(locals, inputs, node.content.binding_use) orelse error.UnsupportedBody;
        }

        fn choiceCoordinate(locals: *const std.AutoHashMapUnmanaged(Graph.GlobalBindingId, u32), inputs: []const FlowPublication.Port, binding: Graph.GlobalBindingId) ?u32 {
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
        fn discoverFlow(self: *Publisher, function: Graph.GlobalFunctionId) anyerror!?*const FlowPublication {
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

        fn appendCallReceiptPorts(
            self: *Publisher,
            snapshots: *Snapshots,
            paths: std.mem.Allocator,
            value: Site,
            binding: Graph.GlobalBindingId,
            next_region: *usize,
            ports: *std.ArrayList(Property),
            values: *std.ArrayList(FlowPublication.Port),
        ) anyerror!void {
            const graph = self.graph;
            const projection = callProjection(graph, value);
            const function = try self.discoverTarget(snapshots, projection.site) orelse return;
            if (graph.function(function).safety_primitive != .none) return;
            const callee = try self.discoverFlow(function) orelse return;
            if (projection.index >= callee.results.len) return;
            const selected = callee.results[projection.index];
            for (callee.outputs) |port| {
                if (port.binding != selected or port.property.kind != .acquisition_receipt) continue;
                try appendReceiptPort(.acquisition_receipt, self.allocator, paths, binding, port.projections, next_region, ports, values);
            }
        }

        fn appendReceiptPort(
            comptime kind: Property.Kind,
            allocator: std.mem.Allocator,
            paths: std.mem.Allocator,
            binding: Graph.GlobalBindingId,
            path: []const Projection,
            next_region: *usize,
            ports: *std.ArrayList(Property),
            values: *std.ArrayList(FlowPublication.Port),
        ) !void {
            comptime std.debug.assert(kind.isReceipt());
            if (findValuePort(values.items, binding, path, kind) != null) return;
            const region = std.math.cast(u31, next_region.*) orelse return error.GraphTooLarge;
            next_region.* += 1;
            const property: Property = .{ .region = region, .kind = kind };
            try ports.append(allocator, property);
            try values.append(allocator, .{ .binding = binding, .property = property, .projections = try paths.dupe(Projection, path) });
        }

        const ValueRoute = struct {
            from: Graph.GlobalBindingId,
            to: Graph.GlobalBindingId,
            source: []const Projection = &.{},
            destination: []const Projection = &.{},
        };

        fn discoverValueRoutes(
            graph: *const Graph.GlobalSemanticGraph,
            allocator: std.mem.Allocator,
            paths: std.mem.Allocator,
            value: Site,
            binding: Graph.GlobalBindingId,
            path: *std.ArrayList(Projection),
            routes: *std.ArrayList(ValueRoute),
        ) anyerror!void {
            const node = graph.node(value);
            switch (node.content) {
                .move_value, .binding_use => try routes.append(allocator, .{
                    .from = if (node.content == .binding_use) node.content.binding_use else relocation.forwardedBinding(graph, node.content.move_value) catch return,
                    .to = binding,
                    .destination = try paths.dupe(Projection, path.items),
                }),
                .struct_value_literal => {
                    const ty = node.ty orelse return;
                    const shape = value_shape.describe(graph, ty);
                    if (shape != .record) return;
                    for (0..shape.record.len) |index| {
                        const projection: Projection = .{ .field = @intCast(index) };
                        const child = literalField(graph, value, projection) catch continue;
                        try path.append(allocator, projection);
                        defer _ = path.pop();
                        try discoverValueRoutes(graph, allocator, paths, child, binding, path, routes);
                    }
                },
                .choice_literal => |choice| {
                    const child = choice.payload orelse return;
                    try path.append(allocator, .{ .variant = try literalVariant(graph, value) });
                    defer _ = path.pop();
                    try discoverValueRoutes(graph, allocator, paths, child, binding, path, routes);
                },
                else => {},
            }
        }

        // A projection stops at the first stored value. Remaining steps
        // name its local ports, independent of the destination's path.
        const ValueSource = struct {
            site: Site,
            path: []const Projection,

            // A constructor with one evaluated child can route the child's
            // result directly into its final ports. Stop at siblings because
            // their evaluation order must be represented explicitly.
            fn callDestination(graph: *const Graph.GlobalSemanticGraph, arena: std.mem.Allocator, root: Site) !ValueSource {
                const direct = ValueSource{ .site = root, .path = &.{} };
                var path: std.ArrayList(Projection) = .empty;
                var site = root;
                while (true) {
                    const step: Projection = switch (graph.node(site).content) {
                        .choice_literal => .{ .variant = try literalVariant(graph, site) },
                        .struct_value_literal => |literal| if (literal.fields.len == 1) .{ .field = 0 } else return direct,
                        else => break,
                    };
                    site = try child(graph, site, step) orelse return direct;
                    try path.append(arena, step);
                }
                if (path.items.len == 0) return direct;
                const producer = graph.node(callProjection(graph, site).site).content;
                if (producer != .function_call or producer.function_call.callee_value != null or
                    graph.function(producer.function_call.callee).safety_primitive != .none or
                    !value_shape.transport(graph, graph.node(site).ty orelse return error.UnsupportedBody).copiesObservations()) return direct;
                return .{ .site = site, .path = path.items };
            }

            fn matches(self: ValueSource, destination: []const Projection, source: []const Projection) bool {
                return destination.len == self.path.len + source.len and
                    FlowPublication.sameProjectionPath(destination[0..self.path.len], self.path) and
                    FlowPublication.sameProjectionPath(destination[self.path.len..], source);
            }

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

            fn project(graph: *const Graph.GlobalSemanticGraph, root: Site, path: []const Projection) !?ValueSource {
                var current = root;
                for (path, 0..) |step, index| {
                    switch (graph.node(current).content) {
                        .choice_literal, .struct_value_literal => current = try child(graph, current, step) orelse return null,
                        else => return .{ .site = current, .path = path[index..] },
                    }
                }
                return .{ .site = current, .path = &.{} };
            }

            const Tag = union(enum) { literal: bool, port: Property };

            // A tag belongs to the enclosing choice, even for an empty variant.
            fn tag(graph: *const Graph.GlobalSemanticGraph, allocator: std.mem.Allocator, boundary: []const FlowPublication.Port, snapshots: *const Snapshots, root: Site, path: []const Projection) !Tag {
                const last = path.len - 1;
                const envelope = try project(graph, root, path[0..last]) orelse return .{ .literal = false };
                if (graph.node(envelope.site).content == .choice_literal)
                    return .{ .literal = path[last].variant == try literalVariant(graph, envelope.site) };
                const source = ValueSource{ .site = envelope.site, .path = path[last - envelope.path.len ..] };
                return .{ .port = try source.property(allocator, graph, boundary, snapshots, .variant_tag) };
            }

            fn property(source: ValueSource, allocator: std.mem.Allocator, graph: *const Graph.GlobalSemanticGraph, boundary: []const FlowPublication.Port, snapshots: *const Snapshots, kind: Property.Kind) !Property {
                var fields: std.ArrayList(Projection) = .empty;
                defer fields.deinit(allocator);
                var path = if (kind.isCustody()) custodyPath(source.path) else source.path;
                const unsupported = if (kind == .acquisition_receipt) error.UnsupportedAcquisition else error.UnsupportedBody;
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
                // A field version is private to the place. Its custody leaf
                // names the same field on either side of a call.
                const key = if (kind == .value_generation) .value_custody else kind.valueKind();
                const leaf = findValuePort(snapshots.aggregate_ports, place.binding, path, key) orelse
                    findValuePort(boundary, place.binding, path, key) orelse return unsupported;
                return if (kind == .value_generation) fieldVersion(leaf.property.region) else leaf.property;
            }
        };

        // A match extracts a subtree. A nested call already wrote one.
        const TransferProjection = union(enum) {
            pointee,
            subtree: []const Projection,
            source: []const Projection,
            destination: []const Projection,
        };

        fn transferValue(
            self: *Publisher,
            allocator: std.mem.Allocator,
            graph: *const Graph.GlobalSemanticGraph,
            boundary: []const FlowPublication.Port,
            snapshots: *const Snapshots,
            binding: Graph.GlobalBindingId,
            root: Site,
            route: TransferProjection,
            sites: *Sites,
            operations: *std.ArrayList(effect_instruction.Instruction),
        ) !void {
            const prefix: []const Projection = if (route == .source) route.source else &.{};
            const values = snapshots.aggregate_ports;
            var path: std.ArrayList(Projection) = .empty;
            defer path.deinit(allocator);
            try path.appendSlice(allocator, prefix);
            const destination = if (route == .pointee) boundary else values;
            for (destination) |leaf| {
                if (leaf.binding != binding) continue;
                const member = if (route == .subtree) relative: {
                    break :relative leaf.relativeTo(route.subtree) orelse continue;
                } else if (route == .pointee) member: {
                    if (!leaf.stored_observation) continue;
                    if (leaf.projections.len == 0 or leaf.projections[0] != .dereference) return error.UnsupportedProjection;
                    break :member leaf.projections[1..];
                } else leaf.projections;
                // A discriminant belongs to the parent of its variant.
                const location = if (leaf.property.kind == .variant_tag) leaf.projections[0 .. leaf.projections.len - 1] else leaf.projections;
                if (route == .destination and location.len >= route.destination.len and
                    FlowPublication.sameProjectionPath(location[0..route.destination.len], route.destination)) continue;
                const target = leaf.property;
                switch (target.kind) {
                    .custody, .value_custody, .variant_tag, .acquisition_receipt, .execution_receipt, .reference_origin => {},
                    else => continue,
                }
                path.shrinkRetainingCapacity(prefix.len);
                try path.appendSlice(allocator, member);
                if (target.kind == .variant_tag) {
                    const tag = try ValueSource.tag(graph, allocator, boundary, snapshots, root, path.items);
                    try operations.append(allocator, switch (tag) {
                        .literal => |active| booleanWrite(target, active),
                        .port => |property| .{ .operation = .{ .property = .{ .target = target, .source = property, .action = .copy } } },
                    });
                    continue;
                }
                var source = try ValueSource.project(graph, root, path.items);
                if (target.kind.isCustody() and path.items.len == 0 and graph.node(root).content == .choice_literal) {
                    // A choice with its own destructor owns the envelope
                    // even when the selected payload carries no custody.
                    if (!@import("../global/types.zig").hasDestructor(graph, graph.binding(binding).ty)) source = null;
                    if (graph.node(root).content.choice_literal.payload) |payload| {
                        if (value_shape.containsCustody(graph, graph.node(payload).ty orelse return error.UnsupportedBody))
                            source = .{ .site = payload, .path = &.{} };
                    }
                }
                const node = if (source) |src| graph.node(src.site).content else null;
                switch (target.kind) {
                    .reference_origin => {
                        const reference = if (source) |src| resolved: {
                            const projection = callProjection(graph, src.site);
                            const producer = graph.node(projection.site).content;
                            if (producer == .function_call and graph.function(producer.function_call.callee).safety_primitive == .none) {
                                try self.requireConstructedResult(producer.function_call.callee, projection.index);
                                break :resolved null;
                            }
                            break :resolved try resolveStoredObservation(graph, allocator, boundary, snapshots, src.site, src.path, prefix.len != 0 or value_shape.transport(graph, graph.binding(binding).ty).movesOwner());
                        } else null;
                        if (reference) |ref| try transportObservation(allocator, target.region, ref, root, sites, operations) else try clearObservation(allocator, target.region, operations);
                    },
                    .custody, .value_custody => {
                        if (node != null and (node.? == .move_value or node.? == .binding_use)) {
                            const origin = try source.?.property(allocator, graph, boundary, snapshots, target.kind);
                            try appendAccessCheck(allocator, sites, operations, root, DiagnosticSite.cleanup_retirement_step, .{ .target = target, .source = origin, .action = .move_linear });
                        } else try appendAccessCheck(allocator, sites, operations, root, DiagnosticSite.result_vacancy_step, .{
                            .target = target,
                            .action = if (source == null) .{ .require_available = false } else .acquire_custody,
                        });
                    },
                    .acquisition_receipt, .execution_receipt => {
                        const receipt: ?Property = if (source) |src| receipt: {
                            const origin = try src.property(allocator, graph, boundary, snapshots, target.kind);
                            // Packing a bare address must present a live receipt.
                            // Moving an aggregate may transport inactive leaves.
                            if (target.kind == .acquisition_receipt and node.? == .binding_use and src.path.len == 0)
                                try appendAccessCheck(allocator, sites, operations, root, DiagnosticSite.receipt_required_step, .{
                                    .target = origin,
                                    .action = .{ .require_available = true },
                                });
                            break :receipt origin;
                        } else null;
                        try appendAccessCheck(allocator, sites, operations, root, DiagnosticSite.receipt_vacancy_step, .{
                            .target = target,
                            .source = receipt,
                            .action = if (receipt != null) .move_linear else .{ .require_available = false },
                        });
                    },
                    else => unreachable,
                }
            }
        }

        fn literalField(graph: *const Graph.GlobalSemanticGraph, site: Site, projection: Projection) !Site {
            const node = graph.node(site);
            if (node.content != .struct_value_literal or projection != .field) return error.UnsupportedBody;
            const literal = node.content.struct_value_literal;
            const fields = value_shape.describe(graph, node.ty orelse return error.UnsupportedBody).literalFields() orelse return error.UnsupportedBody;
            if (projection.field >= fields.len or literal.fields.len != fields.len) return error.UnsupportedBody;
            const name = graph.fields.items[fields.start + projection.field].name;
            return @import("../global/record_literals.zig").suppliedField(graph, literal, projection.field, graph.text(name)) orelse error.UnsupportedBody;
        }

        fn requireProjectedPlainValue(
            self: *Publisher,
            allocator: std.mem.Allocator,
            graph: *const Graph.GlobalSemanticGraph,
            root: Site,
            path: []const Projection,
            inputs: []const Graph.GlobalBindingId,
            boundary: []const FlowPublication.Port,
            snapshots: *const Snapshots,
            locals: *const std.AutoHashMapUnmanaged(Graph.GlobalBindingId, u32),
            ports: []const Property,
            sites: *Sites,
            operations: *std.ArrayList(effect_instruction.Instruction),
        ) !void {
            var current = root;
            var remaining = path;
            while (remaining.len != 0) {
                const node = graph.node(current);
                if (node.content == .binding_use) {
                    const binding = node.content.binding_use;
                    if (std.mem.indexOfScalar(Graph.GlobalBindingId, inputs, binding) != null) return;
                    const value = plainOccupancy(snapshots.aggregate_ports, binding, remaining) orelse return error.UnsupportedBody;
                    try readPosition(allocator, value, root, sites, operations);
                    return;
                }
                current = try literalField(graph, current, remaining[0]);
                remaining = remaining[1..];
            }
            try self.requirePlainValue(allocator, graph, current, inputs, boundary, snapshots, locals, ports, sites, operations);
        }

        // A closed result needs no temporary storage when all reachable
        // checks are discharged and its ports have the construction defaults.
        // In particular a numeric address cannot synthesize an observation.
        fn requireConstructedResult(self: *Publisher, function: Graph.GlobalFunctionId, selected: ?u32) !void {
            const publication = try self.inferFlow(function);
            if (publication.inputs.len != 0 or publication.results.len == 0 or publication.outputs.len == 0)
                return error.UnsupportedBody;
            // Only a destination receiving this result can take custody.
            // A plain read evaluates all arguments but receives no resources.
            const destination = if (selected) |index| blk: {
                if (index >= publication.results.len) return error.UnsupportedBody;
                break :blk publication.results[index];
            } else null;
            for (publication.outputs) |port| {
                if (port.binding != destination and port.property.kind.requiresDisposition()) return error.UnsupportedBody;
            }
            var returns = false;
            for (publication.effects.effects.items) |*effect| {
                if (effect.checks.items.len != 0) return error.UnsupportedBody;
                if (!effect.has_normal_exit) continue;
                for (publication.outputs, 0..) |port, coordinate| {
                    if (!try FlowPublication.constructedPort(self.allocator, effect, port, coordinate)) return error.UnsupportedBody;
                }
                returns = true;
            }
            if (!returns) return error.UnsupportedBody;
        }

        fn lowerClosedCall(
            self: *Publisher,
            allocator: std.mem.Allocator,
            graph: *const Graph.GlobalSemanticGraph,
            expression: Site,
            inputs: []const Graph.GlobalBindingId,
            boundary: []const FlowPublication.Port,
            snapshots: *const Snapshots,
            locals: *const std.AutoHashMapUnmanaged(Graph.GlobalBindingId, u32),
            ports: []const Property,
            sites: *Sites,
            operations: *std.ArrayList(effect_instruction.Instruction),
        ) !void {
            const projection = callProjection(graph, expression);
            const node = graph.node(projection.site).content;
            if (node != .function_call) return error.UnsupportedBody;
            const call = node.function_call;
            if (call.callee_value != null or graph.function(call.callee).safety_primitive != .none) return error.UnsupportedBody;
            try self.requireConstructedResult(call.callee, projection.index);
            for (try selectedCallArguments(graph, call.input, graph.function(call.callee).input)) |argument|
                try self.requirePlainValue(allocator, graph, argument.value, inputs, boundary, snapshots, locals, ports, sites, operations);
        }

        fn requirePlainValue(
            self: *Publisher,
            allocator: std.mem.Allocator,
            graph: *const Graph.GlobalSemanticGraph,
            root: Site,
            inputs: []const Graph.GlobalBindingId,
            boundary: []const FlowPublication.Port,
            snapshots: *const Snapshots,
            locals: *const std.AutoHashMapUnmanaged(Graph.GlobalBindingId, u32),
            ports: []const Property,
            sites: *Sites,
            operations: *std.ArrayList(effect_instruction.Instruction),
        ) !void {
            var pending: std.ArrayList(Site) = .empty;
            defer pending.deinit(allocator);
            try pending.append(allocator, root);
            while (pending.pop()) |site| {
                const node = graph.node(site);
                const ty = node.ty orelse return error.UnsupportedBody;
                if (valueFact(graph, ty) == null) return error.UnsupportedBody;
                switch (node.content) {
                    .int_literal, .float_literal, .bool_literal, .char_literal, .function_address => {},
                    .move_value => {
                        const place = try Place.moved(graph, snapshots, site);
                        if (place.via != null) return error.UnsupportedBody;
                        const binding = place.binding;
                        const coordinate = locals.get(binding) orelse return error.UnsupportedBody;
                        const occupied = ports[coordinate];
                        // Only an initialization bit can be consumed here.
                        // Addressed storage and linear leaves need their own transfer.
                        if (occupied.kind != .local_control or valueFact(graph, ty) != .initialization)
                            return error.UnsupportedBody;
                        for (snapshots.aggregate_ports) |leaf| if (leaf.binding == binding and leaf.property.kind.requiresDisposition())
                            return error.UnsupportedAcquisition;
                        try appendAccessCheck(allocator, sites, operations, site, DiagnosticSite.move_occupancy_step, booleanCheck(occupied.region, occupied.kind));
                        try operations.append(allocator, booleanWrite(occupied, false));
                    },
                    .binding_use => |binding| {
                        if (!locals.contains(binding) and std.mem.indexOfScalar(Graph.GlobalBindingId, inputs, binding) != null) continue;
                        const coordinate = locals.get(binding) orelse {
                            if (staticScalar(graph, binding)) {
                                if (graph.binding(binding).mutability == .variable)
                                    try requireModuleAccess(allocator, operations, sites, site, binding, false);
                                continue;
                            }
                            return error.UnsupportedBody;
                        };
                        // Boolean slots retain their actual value. Their
                        // initialization requires a separate fact.
                        if (valueFact(graph, ty) != .initialization) return error.UnsupportedBody;
                        if (ports[coordinate].kind == .occupancy)
                            try operations.append(allocator, try placeGrant(allocator, sites, site, ports[coordinate].region, .read));
                        try appendAccessCheck(allocator, sites, operations, site, DiagnosticSite.read_occupancy_step, .{
                            .target = ports[coordinate],
                            .action = .{ .require = true },
                        });
                    },
                    .dereference => |read| try requireStorageAccess(allocator, graph, boundary, snapshots, read.pointer, site, .read, sites, operations),
                    .array_index => |access| {
                        // This summary represents whole-array initialization.
                        // Bounds are checked by the native array operation.
                        if (!value_shape.isPlainValue(graph, access.array_type)) return error.UnsupportedBody;
                        try pending.appendSlice(allocator, &.{ access.index, access.array_ptr });
                    },
                    .function_call => |call| {
                        if (call.callee_value != null) return error.UnsupportedBody;
                        const callee = graph.function(call.callee);
                        // This primitive is lowered to immutable type
                        // geometry by both backends. It cannot reach storage.
                        if (callee.safety_primitive == .allocation_metadata_layout) {
                            if (callee.input.len != 0 or callee.output.len != 1) return error.InvalidInterface;
                            _ = try selectedCallArguments(graph, call.input, callee.input);
                            continue;
                        }
                        if (callee.output.len == 0) return error.UnsupportedBody;
                        switch (callee.safety_primitive) {
                            .none => try self.requireConstructedResult(call.callee, null),
                            .prepare_storage_metadata => {
                                const arguments = try selectedCallArguments(graph, call.input, callee.input);
                                for (arguments) |argument|
                                    try self.lowerArgument(allocator, graph, argument.value, inputs, boundary, snapshots, locals, ports, sites, operations);
                                // Plain elements have no companion state. Otherwise
                                // preparation writes the reserved prefix without
                                // reading or initializing any payload slot.
                                const element = try @import("../global/types.zig").storageParticipant(graph, call.callee);
                                if (value_shape.isPlainValue(graph, element)) continue;
                                const accesses = @import("../primitives/registry.zig").memoryAccesses(callee.safety_primitive) orelse return error.UnsupportedBody;
                                const formals = graph.fields.items[callee.input.start..][0..callee.input.len];
                                for (accesses) |access| {
                                    if (!access.backing or access.mode != .write or access.target.storage_domain != null) return error.UnsupportedBody;
                                    const argument = try primitiveArgument(graph, formals, arguments, access.target.input_index);
                                    const address = try resolveReference(graph, allocator, boundary, snapshots, argument, access.target.projections);
                                    try validateBacking(snapshots.checked_inputs.items, allocator, allocator, address, site, sites, operations);
                                    try requireObservationAccess(allocator, address, site, .backing_write, sites, operations);
                                }
                                continue;
                            },
                            else => return error.UnsupportedBody,
                        }
                        const arguments = try selectedCallArguments(graph, call.input, callee.input);
                        var remaining = arguments.len;
                        while (remaining != 0) {
                            remaining -= 1;
                            try pending.append(allocator, arguments[remaining].value);
                        }
                    },
                    .binary_operation => |binary| try pending.appendSlice(allocator, &.{ binary.right, binary.left }),
                    .comparison => |compare| try pending.appendSlice(allocator, &.{ compare.right, compare.left }),
                    .struct_field_access => |field| {
                        // A field read only needs its own path to be intact.
                        var path: std.ArrayList(Projection) = .empty;
                        defer path.deinit(allocator);
                        const storage = try StorageOperand.resolvePlace(graph, site, .{ .allocator = allocator, .reverse = &path });
                        if (storage == .indirect) {
                            try requireStorageAccess(allocator, graph, boundary, snapshots, storage.indirect, site, .read, sites, operations);
                            continue;
                        }
                        const base = graph.node(storage.direct).content;
                        std.mem.reverse(Projection, path.items);
                        if (base == .binding_use) {
                            if (plainOccupancy(snapshots.aggregate_ports, base.binding_use, path.items)) |occupied| {
                                try readPosition(allocator, occupied, site, sites, operations);
                                continue;
                            }
                        }
                        switch (base) {
                            .binding_use => |binding| {
                                if (ownerRegion(boundary, snapshots.aggregate_ports, binding)) |region| {
                                    try requireOwner(allocator, graph, boundary, snapshots.aggregate_ports, binding, region, path.items, site, .read, sites, operations);
                                } else if (std.mem.indexOfScalar(Graph.GlobalBindingId, inputs, binding) == null) {
                                    try pending.append(allocator, field.value);
                                } else if (value_shape.containsCustody(graph, graph.binding(binding).ty)) {
                                    return error.UnsupportedBody;
                                }
                            },
                            else => try pending.append(allocator, field.value),
                        }
                    },
                    .array_literal => |array| {
                        if (array.elements.len != array.length) return error.UnsupportedBody;
                        const elements = graph.node_refs.items[array.elements.start..][0..array.elements.len];
                        var remaining = elements.len;
                        while (remaining != 0) {
                            remaining -= 1;
                            try pending.append(allocator, elements[remaining]);
                        }
                    },
                    .struct_value_literal => |record| {
                        const fields = value_shape.describe(graph, ty).literalFields() orelse return error.UnsupportedBody;
                        // Lexical candidates are resolved by sema. The
                        // runtime record evaluates only its completed fields.
                        if (record.fields.len != fields.len) return error.UnsupportedBody;
                        const values = graph.value_fields.items[record.fields.start..][0..record.fields.len];
                        // The pending list is LIFO. Evaluate fields in the
                        // order in which the Semantic Graph stores them.
                        var remaining = values.len;
                        while (remaining != 0) {
                            remaining -= 1;
                            try pending.append(allocator, values[remaining].value);
                        }
                    },
                    .choice_payload_access => |access| {
                        const envelope = graph.node(access.value);
                        const ty_id = envelope.ty orelse return error.UnsupportedBody;
                        if (envelope.content != .binding_use or valueFact(graph, ty_id) != .choice_tag)
                            return error.UnsupportedBody;
                        const binding = envelope.content.binding_use;
                        const property: Property = if (locals.get(binding)) |coordinate|
                            ports[coordinate]
                        else if (std.mem.indexOfScalar(Graph.GlobalBindingId, inputs, binding)) |ordinal|
                            .{ .region = @intCast(ordinal), .kind = .control }
                        else
                            return error.UnsupportedBody;
                        try appendAccessCheck(allocator, sites, operations, site, DiagnosticSite.choice_payload_step, .{
                            .target = property,
                            .action = .{ .require = try choiceTag(graph, ty_id, access.variant) },
                        });
                    },
                    .choice_literal => |choice| if (choice.payload) |payload| try pending.append(allocator, payload),
                    else => return error.UnsupportedBody,
                }
            }
        }

        // A private field has its own occupancy. Consuming it leaves
        // the reaching snapshot available for substitution into the
        // destination. An indirect load instead checks the selected place.
        fn accessValue(allocator: std.mem.Allocator, graph: *const Graph.GlobalSemanticGraph, boundary: []const FlowPublication.Port, snapshots: *const Snapshots, expression: Site, mode: enum { read, take }, sites: *Sites, operations: *std.ArrayList(effect_instruction.Instruction)) anyerror!void {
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
            var tracked = false;
            for (snapshots.aggregate_ports) |leaf| {
                if (leaf.binding != binding or leaf.projections.len == 0) continue;
                const kind = leaf.property.kind;
                if (kind != .value_occupied and !take and !leaf.privatePosition()) continue;
                if (!try pathsMayOverlap(graph, ty, path.items, leaf.projections)) continue;
                if (leaf.privatePosition()) {
                    if (take) return error.UnsupportedProjection;
                    try readPosition(allocator, leaf.property, expression, sites, operations);
                    continue;
                }
                switch (kind) {
                    .value_occupied => tracked = true,
                    .local_control => {},
                    .generation_snapshot, .reference_origin, .backing_valid => continue,
                    else => return error.UnsupportedProjection,
                }
                try appendAccessCheck(allocator, sites, operations, expression, if (take) DiagnosticSite.move_occupancy_step else DiagnosticSite.read_occupancy_step, booleanCheck(leaf.property.region, kind));
                if (take) try operations.append(allocator, booleanWrite(leaf.property, false));
            }
            if (take and !tracked) return error.UnsupportedProjection;
        }

        const Transition = struct {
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
            boundary: []const FlowPublication.Port,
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
                        .origin = .{ .region = slot.region, .kind = .reference_origin },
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

        // A whole-slot occupancy proof does not cover a subobject consumed
        // through its owner. Only intersecting custody paths constrain a use.
        fn requireIntact(scope: enum { place, value }, allocator: std.mem.Allocator, graph: *const Graph.GlobalSemanticGraph, boundary: []const FlowPublication.Port, selected: ?Snapshots.Slot, binding: Graph.GlobalBindingId, path: []const Projection, site: Site, step: u32, sites: *Sites, operations: *std.ArrayList(effect_instruction.Instruction)) !void {
            const ty = graph.binding(binding).ty;
            const indirect = value_shape.describe(graph, ty) == .reference;
            const child = if (indirect) value_shape.projectedType(graph, ty, .dereference) orelse return error.UnsupportedBody else ty;
            fields: for (boundary) |leaf| {
                const member = leaf.ownedPath(binding, indirect) orelse continue;
                // A place can still host a domain after some of its children
                // have moved. Only it and its enclosing owners need to exist.
                if (scope == .place and member.len > path.len) continue;
                // An unselected variant carries no positive custody obligation.
                // Its fields are checked on the extracted owner instead.
                if (!indirect) for (member) |projection| {
                    if (projection == .variant) continue :fields;
                };
                if (!try pathsMayOverlap(graph, child, path, member)) continue;
                try requireCustody(allocator, selected, leaf.property, true, site, step, sites, operations);
            }
        }

        fn storageWrite(allocator: std.mem.Allocator, sites: *Sites, site: Site, reference: ReferenceOperand, projected: bool, operands: []const effect_instruction.Instruction) !effect_instruction.Instruction {
            return .{ .operation = .{ .access_observation = .{
                .origin = reference.selection(),
                .use = .{ .write = .{
                    .validation = try observationValidation(allocator, reference, site, .write, sites),
                    .operands = operands,
                    .authority = try recordDiagnostic(allocator, sites, site, DiagnosticSite.write_authority_step),
                    .mode = if (projected) .{ .projected = try recordDiagnostic(allocator, sites, site, DiagnosticSite.write_occupancy_step) } else .whole,
                } },
            } } };
        }

        fn commitPlaces(allocator: std.mem.Allocator, places: []const FlowPublication.Port, binding: Graph.GlobalBindingId, prefix: []const Projection, site: Site, sites: *Sites, operations: *std.ArrayList(effect_instruction.Instruction)) !void {
            for (places) |place| {
                if (place.binding != binding or place.relativeTo(prefix) == null) continue;
                if (place.property.kind == .occupancy) {
                    try operations.append(allocator, booleanWrite(place.property, true));
                    continue;
                }
                const reference = ReferenceOperand.current(place.property.region);
                try operations.append(allocator, try storageWrite(allocator, sites, site, reference, false, &.{}));
            }
        }

        fn placeGrant(allocator: std.mem.Allocator, sites: *Sites, site: Site, region: u32, access: enum { read, write }) !effect_instruction.Instruction {
            const write = access == .write;
            return .{
                .operation = .{ .property = booleanCheck(region, if (write) .authority else .read_authority) },
                .diagnostic = try recordDiagnostic(allocator, sites, site, if (write) DiagnosticSite.write_authority_step else DiagnosticSite.read_authority_step),
            };
        }

        fn requireOwner(allocator: std.mem.Allocator, graph: *const Graph.GlobalSemanticGraph, boundary: []const FlowPublication.Port, values: []const FlowPublication.Port, binding: Graph.GlobalBindingId, region: u32, path: []const Projection, site: Site, use: enum { read, write, move, destroy }, sites: *Sites, operations: *std.ArrayList(effect_instruction.Instruction)) !void {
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
            try requireIntact(.value, allocator, graph, boundary, null, binding, path, site, step, sites, operations);
            try requireIntact(.value, allocator, graph, values, null, binding, path, site, step, sites, operations);
        }

        fn requireStorageAccess(
            allocator: std.mem.Allocator,
            graph: *const Graph.GlobalSemanticGraph,
            boundary: []const FlowPublication.Port,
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
            const reference = try resolveReferenceBase(graph, allocator, boundary, snapshots, base, sites, operations, capture);
            if (mode == .observe) {
                try requireLiveObservation(allocator, reference, site, sites, operations);
                // Metadata needs the selected place, never the contents of
                // unrelated fields or permission to read the payload.
                if (path.items.len == 0) return;
            } else try requireObservationAccess(allocator, reference, site, .{ .value = mode == .write }, sites, operations);
            const lexical = Property.isLexicalRegion(reference.region);
            const layout = if (lexical) snapshots.aggregate_ports else boundary;
            const root = FlowPublication.Port.placeRoot(layout, reference.region) orelse return;
            std.mem.reverse(Projection, path.items);
            const diagnostic: u32 = if (mode == .observe) DiagnosticSite.domain_required_step else DiagnosticSite.read_occupancy_step;
            try requireIntact(if (mode == .observe) .place else .value, allocator, graph, layout, snapshots.atOperand(graph, base), root.binding, path.items, site, diagnostic, sites, operations);
        }

        fn requireObservationAccess(
            allocator: std.mem.Allocator,
            reference: ReferenceOperand,
            site: ?Site,
            demand: union(enum) { address, value: bool, backing_write, retire, opaque_slot: []const u32 },
            sites: *Sites,
            operations: *std.ArrayList(effect_instruction.Instruction),
        ) !void {
            const writable = switch (demand) {
                .address => false,
                .value => |write| write,
                .backing_write, .retire, .opaque_slot => true,
            };
            const requires_value = demand == .value;
            const validation = try observationValidation(allocator, reference, site, if (writable and !requires_value) .write else .read, sites);
            try operations.append(allocator, .{ .operation = .{ .access_observation = .{
                .checked_inputs = switch (demand) {
                    .opaque_slot => |inputs| inputs,
                    .retire => if (reference.originProperty() != null) &.{} else null,
                    else => null,
                },
                .origin = reference.selection(),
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
            reference: ReferenceOperand,
            site: ?Site,
            mode: StorageAccess,
            sites: *Sites,
        ) !effect_instruction.Instruction.ObservationAccess.Validation {
            return .{
                .generation = reference.observation,
                .backing = try recordDiagnostic(allocator, sites, site, if (mode == .write) DiagnosticSite.write_backing_step else DiagnosticSite.read_backing_step),
                .temporal = try recordDiagnostic(allocator, sites, site, if (mode == .write) DiagnosticSite.write_generation_step else DiagnosticSite.read_generation_step),
            };
        }

        // The instruction stream determines whether a transition needs
        // reaching storage. Producers never decide this from the syntax.
        fn appendInstructions(
            allocator: std.mem.Allocator,
            arena: std.mem.Allocator,
            identity: *const EffectSummary,
            operations: []const effect_instruction.Instruction,
            destination: usize,
            transitions: *std.ArrayList(Transition),
        ) !void {
            try transitions.ensureUnusedCapacity(allocator, 1);
            for (operations) |instruction| {
                if (instruction.operation == .access_observation) break;
            } else {
                var stream: effect_instruction.Instruction.Cursor = .{ .remaining = operations };
                transitions.appendAssumeCapacity(.{
                    .target = destination,
                    .effect = try identity.publishOnInterface(allocator, &stream),
                });
                return;
            }
            const accesses = try arena.dupe(effect_instruction.Instruction, operations);
            for (accesses) |*instruction| {
                if (instruction.operation == .access_observation and instruction.operation.access_observation.use == .write) {
                    const write = &instruction.operation.access_observation.use.write;
                    write.operands = try arena.dupe(effect_instruction.Instruction, write.operands);
                }
            }
            transitions.appendAssumeCapacity(.{ .target = destination, .accesses = accesses });
        }

        const StorageAccess = enum { observe, read, write };

        // Resolve the observation together with the obligations needed to
        // reach it. Authority and occupancy belong to the subsequent effect:
        // a write may initialize an empty slot, and the RHS precedes the write.
        fn observeReference(
            allocator: std.mem.Allocator,
            graph: *const Graph.GlobalSemanticGraph,
            boundary: []const FlowPublication.Port,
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
            boundary: []const FlowPublication.Port,
            snapshots: *const Snapshots,
            pointer: Site,
            sites: *Sites,
            operations: *std.ArrayList(effect_instruction.Instruction),
        ) !ReferenceOperand {
            if (try borrowRoot(graph, pointer, .read_only, null) != pointer) return error.UnsupportedBody;
            try accessValue(allocator, graph, boundary, snapshots, pointer, .read, sites, operations);
            return resolveReferenceBase(graph, allocator, boundary, snapshots, pointer, sites, operations, null);
        }

        fn resolveReferenceBase(
            graph: *const Graph.GlobalSemanticGraph,
            allocator: std.mem.Allocator,
            boundary: []const FlowPublication.Port,
            snapshots: *const Snapshots,
            base: Site,
            sites: *Sites,
            operations: *std.ArrayList(effect_instruction.Instruction),
            capture: ?ProjectionBuffer,
        ) !ReferenceOperand {
            const place = try StorageOperand.resolvePlace(graph, base, null);
            if (place == .direct and graph.node(place.direct).content == .binding_use) {
                const binding = graph.node(place.direct).content.binding_use;
                if (ownerRegion(boundary, snapshots.aggregate_ports, binding)) |region| {
                    var member: std.ArrayList(Projection) = .empty;
                    defer member.deinit(allocator);
                    _ = try peelFields(graph, base, .{ .allocator = allocator, .reverse = &member });
                    std.mem.reverse(Projection, member.items);
                    try requireOwner(allocator, graph, boundary, snapshots.aggregate_ports, binding, region, member.items, base, .read, sites, operations);
                    return resolveReferenceValue(graph, allocator, boundary, snapshots, base, &.{}, true);
                }
            }
            if (graph.node(base).content == .binding_use) {
                const binding = graph.node(base).content.binding_use;
                if (snapshots.coordinates.get(binding)) |slot| {
                    if (slot.selection) |selection| {
                        // A consumer that cannot retain the projection must
                        // not interpret this observation as the container.
                        if (selection.reverse.len != 0) {
                            const path = capture orelse return error.UnsupportedBody;
                            try path.reverse.appendSlice(path.allocator, selection.reverse);
                        }
                        try checkSelection(allocator, slot, base, sites, operations);
                        return slot.observed();
                    }
                }
            }
            return resolveReference(graph, allocator, boundary, snapshots, base, &.{});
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
                .origin = reference.selection(),
                .use = .{ .observe = try observationValidation(allocator, reference, site, .observe, sites) },
            } } });
        }

        fn slotPayload(graph: *const Graph.GlobalSemanticGraph, inputs: []const Graph.Field, slot: u32) !Graph.GlobalTypeId {
            if (slot >= inputs.len) return error.InvalidInterface;
            const pointer = value_shape.describe(graph, inputs[slot].ty);
            if (pointer != .reference or pointer.reference.mutability != .read_write) return error.InvalidInterface;
            return pointer.reference.child;
        }

        // A transfer has one payload type, regardless of how its endpoints
        // were evaluated. Resolve the contract before evaluating a moved
        // argument. Publish the result only after both endpoints succeed.
        fn opaqueResult(graph: *const Graph.GlobalSemanticGraph, function: Graph.Function, movement: @import("../primitives/registry.zig").OpaqueTransfer, write: ?ValueWrite, ports: []const Property) !?Property {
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
            if (!value_shape.isPlainValue(graph, payload)) return error.UnsupportedOpaquePayload;
            if (movement.source == .value and valueFact(graph, payload) != .initialization) return error.UnsupportedBody;
            if (movement.destination != .result) return null;
            const update = write orelse return error.UnsupportedBody;
            if (update.kind != .initialization or update.field != null or ports[update.target].kind != .local_control)
                return error.UnsupportedBody;
            return ports[update.target];
        }

        fn primitiveArgument(graph: *const Graph.GlobalSemanticGraph, formals: []const Graph.Field, arguments: []const Graph.ValueField, ordinal: u32) !Site {
            if (ordinal >= formals.len) return error.UnsupportedBody;
            return namedArgument(graph, arguments, formals[ordinal].name);
        }

        const ResolvedCall = struct {
            callee: Graph.GlobalFunctionId,
            input: Site,
            capture: ?struct { position: u32, reference: ReferenceOperand, place: ?Site, slot: ?Site } = null,
        };

        fn requireErasedAccess(self: *Publisher, call: Graph.VirtualCall) !Graph.FieldRange {
            const graph = self.graph;
            const method = graph.virtual_registries.items[@intFromEnum(call.safety_methods)];
            const contract = method.safety_contract orelse return error.UnsupportedVirtual;
            const outputs = @import("../global/types.zig").fields(graph, call.output_type) orelse return error.UnsupportedVirtual;
            const inputs = @import("../global/types.zig").fields(graph, call.input_type) orelse return error.UnsupportedVirtual;
            if (call.self_permission == .concurrent or method.contract_input_count != inputs.len or
                method.receiver_input_index != call.self_input_index or call.self_input_index >= inputs.len or
                outputs.len > 1 or (outputs.len == 1 and valueFact(graph, graph.fields.items[outputs.start].ty) != .initialization) or
                contract.invalidates.len != 0 or contract.relocations.len != 0 or
                contract.dependencies.len != 0 or contract.owned_outputs.len != 0 or contract.outcomes.len != 0)
                return error.UnsupportedVirtual;
            if (outputs.len != 0) for (graph.fields.items[inputs.start..][0..inputs.len]) |field| {
                if (value_shape.Value.fromType(graph, field.ty).carries_address) return error.UnsupportedVirtual;
            };
            if (!accessSignature(graph, inputs, inputs)) return error.UnsupportedVirtual;
            const operation = evidence.virtualOperation(graph, call) orelse return error.UnsupportedVirtual;
            const requirement = try self.erased_accesses.getOrPut(self.allocator, operation);
            if (requirement.found_existing) {
                if (!accessSignature(graph, requirement.value_ptr.*, inputs)) return error.UnsupportedVirtual;
            } else requirement.value_ptr.* = inputs;
            return inputs;
        }

        // A concrete receiver may change type at erasure. Its permissions
        // and those of the other arguments must still match the caller.
        fn accessSignature(graph: *const Graph.GlobalSemanticGraph, contract: Graph.FieldRange, concrete: Graph.FieldRange) bool {
            if (contract.len != concrete.len) return false;
            for (0..contract.len) |ordinal| {
                const expected = value_shape.describe(graph, graph.fields.items[contract.start + ordinal].ty);
                const ty = graph.fields.items[concrete.start + ordinal].ty;
                const actual = value_shape.describe(graph, ty);
                if (expected == .reference) {
                    if (actual != .reference or actual.reference.mutability == .concurrent or
                        expected.reference.mutability != actual.reference.mutability) return false;
                } else if (value_shape.Value.fromType(graph, graph.fields.items[contract.start + ordinal].ty).carries_address) {
                    if (!value_shape.Value.fromType(graph, ty).carries_address) return false;
                } else if (valueFact(graph, ty) != .initialization) return false;
            }
            return true;
        }

        /// Link erased entry requirements once, after all roots have been
        /// lowered. A concrete call still applies the full implementation.
        pub fn checkErasedRequirements(self: *Publisher, descriptor: Graph.Virtualize) !void {
            const graph = self.graph;
            for (0..descriptor.methods.len) |index| {
                const contract = self.erased_accesses.get(.{ .contract = descriptor.contract_decl, .index = @intCast(index) }) orelse continue;
                const implementation = graph.function_refs.items[descriptor.methods.start + index];
                const entry = self.flows.get(implementation) orelse return error.UnsupportedVirtual;
                if (entry != .published or descriptor.domains.len != 0) return error.UnsupportedVirtual;
                const publication = entry.published;
                const signature = graph.function(implementation);
                if (!accessSignature(graph, contract, signature.input) or publication.outputs.len != signature.output.len) return error.UnsupportedVirtual;
                // Only direct arguments have been validated by the caller.
                // A reference stored inside one of them has its own generation.
                var writable = try std.DynamicBitSetUnmanaged.initEmpty(self.allocator, publication.inputs.len);
                defer writable.deinit(self.allocator);
                for (publication.inputs, 0..) |port, ordinal| {
                    const shape = value_shape.describe(graph, graph.binding(port.binding).ty);
                    if (port.projections.len != 0 or shape != .reference) return error.UnsupportedVirtual;
                    if (shape.reference.mutability == .read_write) writable.set(ordinal);
                }
                for (publication.effects.effects.items) |*effect| {
                    if (!effect.requiresOnlyAccess(&writable)) return error.UnsupportedVirtual;
                    if (!effect.has_normal_exit) continue;
                    for (publication.inputs, 0..) |_, port| {
                        if (!effect.exitPreservesEntry(port)) return error.UnsupportedVirtual;
                    }
                    if (publication.outputs.len != 0 and
                        !effect.exitIsBooleanConstant(publication.inputs.len, true)) return error.UnsupportedVirtual;
                }
            }
        }

        fn verifyVirtualDescriptor(self: *Publisher, descriptor: Graph.Virtualize) !void {
            const graph = self.graph;
            if (descriptor.domains.len != 0) return error.UnsupportedVirtual;
            const methods = graph.virtual_registry_refs.items[descriptor.safety_methods.start..][0..descriptor.safety_methods.len];
            const implementations = graph.function_refs.items[descriptor.methods.start..][0..descriptor.methods.len];
            if (methods.len != implementations.len) return error.InvalidInterface;
            for (methods, implementations) |registry, implementation| {
                const method = graph.virtual_registries.items[@intFromEnum(registry)];
                const contract = method.safety_contract orelse return error.UnsupportedVirtual;
                if (contract.bounded_access or contract.isolated or contract.general_conditions) return error.UnsupportedVirtual;
                inline for (@typeInfo(@TypeOf(contract)).@"struct".fields) |field| {
                    if (comptime @typeInfo(field.type) == .pointer and
                        !std.mem.eql(u8, field.name, "outcomes") and !std.mem.eql(u8, field.name, "owned_outputs") and !std.mem.eql(u8, field.name, "dependencies") and
                        !std.mem.eql(u8, field.name, "relocations") and !std.mem.eql(u8, field.name, "invalidates") and !std.mem.eql(u8, field.name, "transfers"))
                    {
                        if (@field(contract, field.name).len != 0) return error.UnsupportedVirtual;
                    }
                }
                const signature = graph.function(implementation);
                const publication = try self.inferFlow(implementation);
                const inputs = graph.binding_refs.items[signature.input_bindings.start..][0..signature.input_bindings.len];
                const allocator = self.allocator;
                var operations: std.ArrayList(effect_instruction.Instruction) = .empty;
                defer operations.deinit(allocator);
                // A transfer preserves the complete result, including each
                // capture. No fresh owner or extra dependency is implied.
                for (contract.transfers) |transfer| {
                    if (transfer.input_index >= inputs.len or transfer.output_index >= publication.results.len) return error.InvalidInterface;
                    const result = publication.results[transfer.output_index];
                    if (!value_shape.transport(graph, graph.binding(result).ty).movesOwner()) return error.UnsupportedVirtual;
                    if (!publication.provesForwardedResult(result, inputs[transfer.input_index]))
                        return error.VirtualTransferNotProven;
                }
                for (contract.relocations) |move| {
                    if (move.source >= inputs.len or move.destination >= inputs.len) return error.InvalidInterface;
                    try transferPlaces(graph, allocator, publication.inputs, inputs[move.source], inputs[move.destination], &operations);
                }
                var expected: ?EffectSummary = null;
                defer if (expected) |*summary| summary.deinit(allocator);
                for (publication.effects.effects.items) |*effect| {
                    if (!effect.has_normal_exit) continue;
                    if (operations.items.len != 0) {
                        if (expected == null) {
                            var cursor: effect_instruction.Instruction.Cursor = .{ .remaining = operations.items };
                            expected = try effect.publishOnInterface(allocator, &cursor);
                        }
                        if (!try effect.matchesContract(allocator, &expected.?)) return error.VirtualRelocationNotProven;
                        continue;
                    }
                    for (publication.inputs, 0..) |port, coordinate| {
                        const kind = port.property.kind;
                        if (kind == .value_custody or kind == .value_occupied) {
                            const transferred = for (contract.transfers) |transfer| {
                                if (inputs[transfer.input_index] == port.binding) break true;
                            } else false;
                            if (transferred) {
                                if (kind == .value_occupied and effect.exitIsBooleanConstant(coordinate, false)) continue;
                                if (kind == .value_custody and try effect.exitProvesVacantCustody(allocator, coordinate, null)) continue;
                                return error.VirtualTransferNotProven;
                            }
                        }
                        if (kind.isControl() or effect.exitPreservesEntry(coordinate)) continue;
                        // An alias reflection grants no permission of its own.
                        // Every actual writer must pass this same loop.
                        if (kind == .occupancy and effect.reflectsWrites(coordinate)) continue;
                        if (kind == .occupancy and port.projections.len == 0 and effect.exitIsBooleanConstant(coordinate, true)) {
                            for (contract.invalidates) |ordinal| {
                                if (ordinal >= inputs.len) return error.InvalidInterface;
                                if (inputs[ordinal] == port.binding) break;
                            } else return error.VirtualInputNotPreserved;
                            continue;
                        }
                        return error.VirtualInputNotPreserved;
                    }
                }
                try self.proveVirtualOwnership(publication, contract.owned_outputs, null);
                for (contract.outcomes) |outcome| {
                    if (outcome.input_index != null or outcome.input_dereference) return error.UnsupportedVirtual;
                    inline for (@typeInfo(@TypeOf(outcome)).@"struct".fields) |field| {
                        if (comptime @typeInfo(field.type) == .pointer and !std.mem.eql(u8, field.name, "owned_outputs") and !std.mem.eql(u8, field.name, "dependencies")) {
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
                    try self.proveVirtualOwnership(publication, outcome.owned_outputs, active);
                }
                try self.proveVirtualResults(publication, inputs, contract);
            }
        }

        fn proveVirtualResults(self: *Publisher, publication: *const FlowPublication, inputs: []const Graph.GlobalBindingId, contract: @import("../primitives/schema.zig").MethodSafetyContract) !void {
            const allocator = self.allocator;
            const allowed = try allocator.alloc(bool, publication.inputs.len + publication.outputs.len);
            defer allocator.free(allowed);
            results: for (publication.results, 0..) |result, ordinal| {
                // Exact forwarding already proves every result path
                // against its input, including conditional absence.
                for (contract.transfers) |transfer| {
                    if (transfer.output_index == ordinal) continue :results;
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
                    var owns = std.mem.indexOfScalar(u32, contract.owned_outputs, @intCast(ordinal)) != null;
                    for (contract.outcomes) |outcome| {
                        if (outcome.output_index != ordinal or outcome.variant_index.? != variant or active == null) continue;
                        if (std.mem.indexOfScalar(u32, outcome.owned_outputs, @intCast(ordinal)) != null) owns = true;
                    }
                    for (publication.inputs, 0..) |port, coordinate| {
                        for (contract.dependencies) |dep| {
                            if (dep.output_index == ordinal and inputs[dep.input_index] == port.binding) allowed[coordinate] = true;
                        }
                        for (contract.outcomes) |outcome| {
                            if (outcome.output_index != ordinal or outcome.variant_index.? != variant or active == null) continue;
                            for (outcome.dependencies) |dep| {
                                if (dep.output_index == ordinal and inputs[dep.input_index] == port.binding) allowed[coordinate] = true;
                            }
                        }
                    }
                    for (publication.outputs, publication.inputs.len..) |port, coordinate| {
                        if (port.binding != result) continue;
                        for (publication.effects.effects.items) |*effect| {
                            switch (port.property.kind) {
                                .reference_origin, .generation_snapshot => if (!try effect.exitUsesOnly(allocator, coordinate, active, allowed))
                                    return error.VirtualDependencyNotProven,
                                .value_custody, .custody => if (!owns and !try effect.exitProvesVacantCustody(allocator, coordinate, active))
                                    return error.VirtualOwnershipNotProven,
                                else => {},
                            }
                        }
                    }
                }
            }
        }

        fn proveVirtualOwnership(self: *Publisher, publication: *const FlowPublication, outputs: []const u32, active: ?usize) !void {
            for (outputs) |output| {
                if (output >= publication.results.len) return error.InvalidInterface;
                const binding = publication.results[output];
                const coordinate = for (publication.outputs, publication.inputs.len..) |port, index| {
                    if (port.binding == binding and port.property.kind == .value_custody) break index;
                } else return error.VirtualOwnershipNotProven;
                for (publication.effects.effects.items) |*effect| {
                    if (!try effect.exitProvesFreshCustody(self.allocator, coordinate, active))
                        return error.VirtualOwnershipNotProven;
                }
            }
        }

        fn virtualDescriptor(self: *Publisher, snapshots: *Snapshots, binding: Graph.GlobalBindingId) !Graph.Virtualize {
            const allocator = self.allocator;
            const graph = self.graph;
            var path: std.ArrayList(Graph.GlobalBindingId) = .empty;
            defer path.deinit(allocator);
            var current = binding;
            const id = search: {
                while (path.items.len < snapshots.coordinates.count()) {
                    if (snapshots.virtual_descriptors.get(current)) |id| break :search id;
                    const slot = graph.binding(current);
                    if (!snapshots.coordinates.contains(current) or value_shape.describe(graph, slot.ty) != .virtual)
                        return error.UnsupportedVirtual;
                    try path.append(allocator, current);
                    const initializer = slot.initialization orelse return error.UnsupportedVirtual;
                    const expression = graph.node(initializer).content;
                    switch (expression) {
                        .virtualize => |id| break :search id,
                        .binding_use => |source| current = source,
                        else => {
                            // Only a whole handle forwarded from the same formal on
                            // every returning path preserves the dispatch identity.
                            const projection = callProjection(graph, initializer);
                            const node = graph.node(projection.site).content;
                            if (node != .function_call or node.function_call.callee_value != null) return error.UnsupportedVirtual;
                            const call = node.function_call;
                            const callee = try self.inferFlow(call.callee);
                            if (projection.index >= callee.results.len) return error.InvalidInterface;
                            const source = callee.exactReferenceSource(callee.results[projection.index]) orelse return error.UnsupportedVirtual;
                            const formal = graph.binding(source.binding);
                            if (source.projections.len != 0 or !@import("../global/types.zig").equal(graph, formal.ty, slot.ty))
                                return error.UnsupportedVirtual;
                            const arguments = try selectedCallArguments(graph, call.input, graph.function(call.callee).input);
                            const argument = graph.node(try namedArgument(graph, arguments, formal.name)).content;
                            if (argument != .binding_use) return error.UnsupportedVirtual;
                            current = argument.binding_use;
                        },
                    }
                }
                return error.UnsupportedVirtual;
            };
            for (path.items) |slot| try snapshots.virtual_descriptors.put(allocator, slot, id);
            return graph.virtualizes.items[@intFromEnum(id)];
        }

        fn demandForwardedPointees(self: *Publisher, graph: *const Graph.GlobalSemanticGraph, allocator: std.mem.Allocator, input: Site, target: ?Graph.GlobalFunctionId, formals: []const Graph.GlobalBindingId, traversed: *std.AutoHashMapUnmanaged(Graph.GlobalBindingId, void)) !void {
            if (target) |id| {
                const function = graph.function(id);
                if (function.safety_primitive != .relocate and function.safety_primitive != .execution_lend and (function.safety_primitive != .none or function.body == null)) return;
            }
            const packet = graph.node(input).content;
            if (packet != .struct_value_literal) return;
            const fields = packet.struct_value_literal.fields;
            const arguments = graph.value_fields.items[fields.start..][0..fields.len];
            for (arguments) |argument| {
                const node = graph.node(argument.value).content;
                if (node != .binding_use or std.mem.indexOfScalar(Graph.GlobalBindingId, formals, node.binding_use) == null)
                    continue;
                const shape = value_shape.describe(graph, graph.binding(node.binding_use).ty);
                if (shape == .virtual) {
                    const id = target orelse {
                        try traversed.put(allocator, node.binding_use, {});
                        continue;
                    };
                    const callee = try self.discoverFlow(id) orelse continue;
                    for (callee.inputs) |port| {
                        if (port.property.kind != .generation or !std.mem.eql(u8, graph.text(graph.binding(port.binding).name), graph.text(argument.name))) continue;
                        try traversed.put(allocator, node.binding_use, {});
                        break;
                    }
                } else if (shape == .reference and (value_shape.containsObservation(graph, shape.reference.child) or value_shape.containsCustody(graph, shape.reference.child)))
                    try traversed.put(allocator, node.binding_use, {});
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

        const Dispatch = struct {
            callee: Graph.GlobalFunctionId,
            handle: Site,
            receiver: ?Site,
        };

        // Discovery is speculative. Reachable calls repeat selection against
        // the cached descriptor and report unsupported dispatch at the use.
        fn discoverTarget(self: *Publisher, snapshots: *Snapshots, site: Site) !?Graph.GlobalFunctionId {
            const graph = self.graph;
            const node = graph.node(site).content;
            if (node == .function_call and node.function_call.callee_value == null) return node.function_call.callee;
            if (node != .virtual_call) return null;
            const previous = self.failure;
            defer self.failure = previous;
            const dispatch = self.selectDispatch(snapshots, graph.virtual_calls.items[@intFromEnum(node.virtual_call)]) catch |err| {
                if (unsupportedFlow(err) != null) return null;
                return err;
            };
            return if (dispatch) |known| known.callee else null;
        }

        // A unique implementation fixes code and receiver layout only.
        // Never import the creating expression as the current receiver.
        fn uniqueDescriptor(graph: *const Graph.GlobalSemanticGraph, ty: Graph.GlobalTypeId) ?Graph.Virtualize {
            const shape = value_shape.describe(graph, ty);
            if (shape != .virtual) return null;
            const contract = evidence.contractDefinition(graph, shape.virtual) orelse return null;
            var selected: ?Graph.Virtualize = null;
            for (graph.virtualizes.items) |candidate| {
                if (candidate.contract_decl != contract) continue;
                const types = @import("../global/types.zig");
                if (candidate.domains.len != 0 or !types.equal(graph, candidate.virtual_type, ty)) return null;
                if (selected) |prior| {
                    if (prior.concrete_type != candidate.concrete_type or !std.mem.eql(Graph.GlobalFunctionId, graph.function_refs.items[prior.methods.start..][0..prior.methods.len], graph.function_refs.items[candidate.methods.start..][0..candidate.methods.len])) return null;
                }
                selected = candidate;
            }
            return selected;
        }

        fn selectDispatch(self: *Publisher, snapshots: *Snapshots, call: Graph.VirtualCall) !?Dispatch {
            const graph = self.graph;
            const address = graph.node(call.handle).content;
            const descriptor = switch (address) {
                .address_of => |target| known: {
                    const handle = graph.node(target).content;
                    if (handle == .struct_field_access) return null;
                    if (handle != .binding_use) return error.UnsupportedVirtual;
                    if (graph.binding(handle.binding_use).initialization == null) return null;
                    break :known try self.virtualDescriptor(snapshots, handle.binding_use);
                },
                .binding_use => |binding| indirect: {
                    const pointer = value_shape.describe(graph, graph.binding(binding).ty);
                    if (pointer != .reference) return error.UnsupportedVirtual;
                    break :indirect uniqueDescriptor(graph, pointer.reference.child) orelse return null;
                },
                else => return error.UnsupportedVirtual,
            };
            if (call.method_index >= descriptor.methods.len or call.method_index >= descriptor.safety_methods.len)
                return error.InvalidInterface;
            const registry = graph.virtual_registry_refs.items[descriptor.safety_methods.start + call.method_index];
            const method = graph.virtual_registries.items[@intFromEnum(registry)];
            if (method.receiver_input_index != call.self_input_index) return error.UnsupportedVirtual;
            const callee = graph.function_refs.items[descriptor.methods.start + call.method_index];
            const concrete = graph.function(callee);
            if (call.self_input_index >= concrete.input.len or concrete.safety_primitive != .none) return error.UnsupportedVirtual;
            const receiver_ty = graph.fields.items[concrete.input.start + call.self_input_index].ty;
            const receiver = graph.semanticType(receiver_ty);
            const captured_ty = graph.node(descriptor.value).ty orelse return error.UnsupportedVirtual;
            const captured = graph.semanticType(captured_ty);
            if (receiver != .pointer or captured != .pointer or
                (receiver.pointer.mutability == .read_write and captured.pointer.mutability != .read_write))
                return error.UnsupportedVirtual;
            if (address == .binding_use) return .{ .callee = callee, .handle = call.handle, .receiver = null };
            return .{ .callee = callee, .handle = address.address_of, .receiver = descriptor.value };
        }

        fn resolveCall(self: *Publisher, graph: *const Graph.GlobalSemanticGraph, site: Site, boundary: []const FlowPublication.Port, snapshots: *Snapshots, allocator: std.mem.Allocator) !?ResolvedCall {
            const node = graph.node(site).content;
            if (node == .function_call) {
                const call = node.function_call;
                if (call.callee_value != null) return null;
                const primitive = graph.function(call.callee).safety_primitive;
                switch (@import("../primitives/registry.zig").forPrimitive(primitive).value) {
                    .raw_storage => return error.UnsupportedAcquisition,

                    else => {},
                }
                if (primitive != .none and primitive != .relocate and primitive != .execution_lend) return null;
                return .{ .callee = call.callee, .input = call.input };
            }
            if (node != .virtual_call) return null;
            const call = graph.virtual_calls.items[@intFromEnum(node.virtual_call)];
            const dispatch = try self.selectDispatch(snapshots, call) orelse return null;
            // The descriptor selects code. Only the handle carries the receiver
            // origin and generation captured when the value was constructed.
            const reference = try resolveReference(graph, allocator, boundary, snapshots, dispatch.handle, if (dispatch.receiver == null) &.{.dereference} else &.{});
            return .{
                .callee = dispatch.callee,
                .input = call.input,
                .capture = .{
                    .position = call.self_input_index,
                    .reference = reference,
                    // An explicit address fixes a place, never its contents.
                    // A computed pointer cannot be evaluated again at dispatch.
                    .slot = if (dispatch.receiver == null) dispatch.handle else null,
                    .place = if (dispatch.receiver) |receiver| switch (graph.node(receiver).content) {
                        .address_of => |target| if (graph.node(target).content == .binding_use) receiver else null,
                        else => null,
                    } else null,
                },
            };
        }

        const BorrowedPlace = struct {
            binding: Graph.GlobalBindingId,
            writable: bool,
            flow: struct {
                uses: ?*const Use = null,
                outgoing: bool = false,
                changed: bool = false,
                renewed: bool = true,
            } = .{},
            const Use = struct {
                when: []const EffectSummary.BoundView.Decisions.Choice,
                next: ?*const Use,
            };

            fn claim(place: *BorrowedPlace, arena: std.mem.Allocator, decisions: *const EffectSummary.BoundView.Decisions) !void {
                var cursor = place.flow.uses;
                while (cursor) |prior| : (cursor = prior.next) {
                    if (!decisions.excludes(prior.when)) return error.UnsupportedBody;
                }
                const use = try arena.create(Use);
                use.* = .{ .when = try arena.dupe(EffectSummary.BoundView.Decisions.Choice, decisions.path.items), .next = place.flow.uses };
                place.flow.uses = use;
            }

            // Disjoint guards of depth d each cover exactly 2^-d of the
            // assignments. Carry pairs towards bit zero to check totality
            // exactly, including guards deeper than the machine word.
            fn covered(place: BorrowedPlace, allocator: std.mem.Allocator, bits: *std.ArrayList(bool)) !bool {
                bits.clearRetainingCapacity();
                var cursor = place.flow.uses;
                while (cursor) |use| : (cursor = use.next) {
                    var depth = use.when.len;
                    if (depth >= bits.items.len) try bits.appendNTimes(allocator, false, depth + 1 - bits.items.len);
                    while (bits.items[depth]) {
                        if (depth == 0) return false;
                        bits.items[depth] = false;
                        depth -= 1;
                    }
                    bits.items[depth] = true;
                }
                return bits.items.len != 0 and bits.items[0] and std.mem.indexOfScalar(bool, bits.items[1..], true) == null;
            }
        };

        // Bind each place once. All exits share the same entry state.
        fn bindPlaces(allocator: std.mem.Allocator, graph: *const Graph.GlobalSemanticGraph, borrowed: *std.AutoArrayHashMapUnmanaged(u32, BorrowedPlace), ports: []const Property, binding: []const u32, alternatives: []const EffectSummary, values: []const FlowPublication.Port) !void {
            var decisions: EffectSummary.BoundView.Decisions = .{};
            defer decisions.deinit(allocator);
            var bits: std.ArrayList(bool) = .empty;
            defer bits.deinit(allocator);
            for (alternatives) |*effect| {
                const view: EffectSummary.BoundView = .{ .effect = effect, .ports = ports, .binding = binding, .decisions = &decisions };
                if (!try view.mayReturn()) continue;
                try verifyBorrowedRecordEffects(graph, borrowed, ports, binding, effect);
                var paths = std.heap.ArenaAllocator.init(allocator);
                defer paths.deinit();
                defer {
                    for (borrowed.values()) |*place| place.flow = .{};
                }
                // Normal destruction is a terminal destination. Resolve
                // the consumed token, which may have moved before the call.
                for (effect.checks.items, 0..) |check, index| {
                    if (!check.consumes) continue;
                    while (true) {
                        if (try view.consumedCustodyRegion(allocator, index)) |region| {
                            if (borrowed.getPtr(region)) |source| {
                                source.flow.outgoing = true;
                                try source.claim(paths.allocator(), &decisions);
                            }
                        }
                        if (!decisions.advance()) break;
                    }
                }
                // Project each destination independently. Retaining a token
                // and forwarding it are competing uses of that same token.
                for (borrowed.keys(), borrowed.values()) |region, *place| {
                    while (true) {
                        const change = try EffectSummary.OwnerExit.resolve(view, allocator, region);
                        if (change != .preserved) {
                            if (!place.writable) return error.UnsupportedBody;
                            for (values) |leaf| {
                                if (leaf.binding != place.binding or leaf.property.kind == .occupancy or leaf.property.kind == .custody) continue;
                                const kind = leaf.property.kind;
                                if (kind == .backing_valid) {
                                    // Moving a safe reference must frame its referent.
                                    const backing = try view.post(allocator, leaf.property) orelse return error.UnsupportedProjection;
                                    if (backing != .entry or !std.meta.eql(backing.entry, leaf.property)) return error.UnsupportedProjection;
                                    continue;
                                }
                                const observation = kind == .reference_origin or kind == .generation_snapshot;
                                if (!observation and kind != .value_custody) return error.UnsupportedProjection;
                                const expected: EffectSummary.ExitLeaf = if (change == .received) blk: {
                                    const source = borrowed.get(change.received.source) orelse return error.UnsupportedProjection;
                                    const member = findValuePort(values, source.binding, leaf.projections, kind) orelse return error.UnsupportedProjection;
                                    break :blk .{ .entry = member.property };
                                } else if (observation) .absent_observation else .vacant_custody;
                                const actual = try view.post(allocator, leaf.property) orelse return error.UnsupportedProjection;
                                if (!std.meta.eql(actual, expected)) return error.UnsupportedProjection;
                                if (observation) continue;
                                const version = try view.post(allocator, fieldVersion(leaf.property.region)) orelse return error.UnsupportedProjection;
                                if (version != .fresh) place.flow.renewed = false;
                            }
                            if (change == .received) {
                                const source = borrowed.getPtr(change.received.source) orelse return error.UnsupportedBody;
                                source.flow.outgoing = true;
                                try source.claim(paths.allocator(), &decisions);
                            }
                        }
                        switch (change) {
                            .preserved => try place.claim(paths.allocator(), &decisions),
                            .vacant => {},
                            .received => |receipt| if (!receipt.renewed) {
                                place.flow.renewed = false;
                            },
                        }
                        if (change != .preserved) place.flow.changed = true;
                        if (!decisions.advance()) break;
                    }
                }
                // Entry obligations are emitted by the operations that
                // use each place and retain their original control guards.
                for (borrowed.keys(), borrowed.values()) |region, place| {
                    if (place.flow.outgoing) {
                        if (!place.flow.renewed or !try place.covered(allocator, &bits)) return error.UnsupportedBody;
                    } else if (place.flow.changed and !try view.requiresVacantCustody(region)) return error.UnsupportedBody;
                }
            }
        }

        fn verifyBorrowedRecordEffects(graph: *const Graph.GlobalSemanticGraph, borrowed: *const std.AutoArrayHashMapUnmanaged(u32, BorrowedPlace), ports: []const Property, binding: []const u32, effect: *const EffectSummary) !void {
            if (!effect.has_normal_exit) return;
            for (binding, 0..) |coordinate, formal| {
                if (coordinate >= ports.len) continue;
                // Moving a value binds its own custody and occupancy to the
                // place. Only a borrow has a frame obligation here.
                switch (effect.ports[formal].kind) {
                    .value_custody, .value_occupied => continue,
                    else => {},
                }
                const actual = ports[coordinate];
                if (!Property.isLexicalRegion(actual.region)) continue;
                switch (actual.kind) {
                    .occupancy, .generation, .custody, .backing_valid => {},
                    else => continue,
                }
                const local: Graph.GlobalBindingId = @enumFromInt(Property.lexicalOrdinal(actual.region));
                if (@intFromEnum(local) >= graph.bindings.items.len) continue;
                if (effect.framedByDistinctBindings(formal, binding)) continue;
                const ty = graph.binding(local).ty;
                if (value_shape.transport(graph, ty).movesOwner()) {
                    if (!borrowed.contains(actual.region) and !effect.exitPreservesEntry(formal)) return error.UnsupportedBody;
                    continue;
                }
                if (!value_shape.transport(graph, ty).copiesObservations()) continue;
                // The field ports have their own values. Until replacement
                // transports all of them, a call must preserve whole storage.
                if (effect.exitPreservesEntryIdentity(formal)) continue;
                if ((actual.kind == .occupancy or actual.kind == .backing_valid) and effect.exitIsBooleanConstant(formal, true))
                    continue;
                return error.UnsupportedBody;
            }
        }

        fn requireFormalBacking(inputs: []const u32, address: ReferenceOperand) !void {
            if (std.mem.indexOfScalar(u32, inputs, address.region) == null) return error.UnsupportedStorageEstablishment;
        }

        fn validateBacking(inputs: []const u32, allocator: std.mem.Allocator, arena: std.mem.Allocator, reference: ReferenceOperand, site: Site, sites: *Sites, operations: *std.ArrayList(effect_instruction.Instruction)) !void {
            const origin = reference.originProperty() orelse return requireFormalBacking(inputs, reference);
            try operations.append(arena, .{ .operation = .{ .access_observation = .{
                .origin = origin,
                .checked_inputs = inputs,
                .use = .{ .observe = try observationValidation(allocator, reference, site, .observe, sites) },
            } } });
        }

        // A generation can survive solely to reflect aliasing writes. A real
        // observation also requires backing_valid, retained by its check.
        // Transporting a raw address alone cannot establish that guarantee.
        fn hasBackingPort(inputs: []const FlowPublication.Port, region: u32) bool {
            for (inputs) |input| if (input.property.region == region and input.property.kind == .backing_valid) return true;
            return false;
        }

        fn isAddressPort(graph: *const Graph.GlobalSemanticGraph, port: FlowPublication.Port) !bool {
            return value_shape.Value.fromType(graph, try portType(graph, port)).carries_address;
        }

        fn portType(graph: *const Graph.GlobalSemanticGraph, port: FlowPublication.Port) !Graph.GlobalTypeId {
            var ty = graph.binding(port.binding).ty;
            for (port.projections) |step| {
                if (step == .dereference and value_shape.describe(graph, ty) == .virtual) {
                    const descriptor = uniqueDescriptor(graph, ty) orelse return error.UnsupportedVirtual;
                    ty = graph.node(descriptor.value).ty orelse return error.UnsupportedProjection;
                }
                ty = value_shape.projectedType(graph, ty, step) orelse return error.UnsupportedProjection;
            }
            return ty;
        }

        fn bindReference(graph: *const Graph.GlobalSemanticGraph, allocator: std.mem.Allocator, ports: []const Property, callee: *const FlowPublication, ordinal: usize, reference: ReferenceOperand, origins: *std.ArrayList(?Property)) !u32 {
            const inputs = callee.inputs;
            const formal = inputs[ordinal].property;
            if (formal.kind == .authority) {
                const shape = value_shape.describe(graph, try portType(graph, inputs[ordinal]));
                if (shape == .reference and shape.reference.mutability == .read_only) {
                    // Withhold only this view's write grant. Never suppress
                    // a change of authority observable by the caller.
                    for (callee.effects.effects.items) |*effect| {
                        if (effect.has_normal_exit and !effect.exitPreservesEntry(ordinal))
                            return error.UnsupportedProjection;
                    }
                    return EffectSummary.absent_input;
                }
            }
            // Bind the snapshot directly. Resolve the referent against the
            // reaching storage versions only if the callee needs them.
            if (reference.originProperty()) |origin| {
                if (formal.kind != .generation_snapshot and !inputs[ordinal].stored_observation) for (inputs) |other| {
                    if (other.property.region != formal.region or other.property.kind != .generation) continue;
                    if (origins.items.len == 0) {
                        try origins.resize(allocator, inputs.len);
                        @memset(origins.items, null);
                    }
                    origins.items[ordinal] = origin;
                    return EffectSummary.discarded_result;
                };
            }
            return referenceCoordinate(ports, reference, formal.kind);
        }

        fn referenceCoordinate(ports: []const Property, reference: ReferenceOperand, kind: Property.Kind) !u32 {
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

        const CallProjection = struct { site: Site, index: u32 = 0 };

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
                return fromPlace(graph, try peelFields(graph, site, capture));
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
            // The evaluated address of a syntactically direct store.
            address: ?Site = null,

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

        fn storeOperand(graph: *const Graph.GlobalSemanticGraph, site: Site) ?Store {
            return switch (graph.node(site).content) {
                .function_call => |call| store: {
                    if (call.callee_value != null) return null;
                    const function = graph.function(call.callee);
                    const move = @import("../primitives/registry.zig").opaqueTransfer(function.safety_primitive) orelse return null;
                    // With no retention domain a value-to-slot transfer is
                    // an ordinary evaluated store. Preserve the source move.
                    if (move.source != .value or move.storage != null) return null;
                    const arguments = selectedCallArguments(graph, call.input, function.input) catch return null;
                    if (arguments.len != 2) return null;
                    break :store pointerStore(graph, arguments[move.destination.slot].value, arguments[move.source.value].value);
                },
                .pointer_assignment => |write| pointerStore(graph, write.pointer, write.value),
                .struct_field_store => |write| .{
                    .target = StorageOperand.fromAddress(graph, write.struct_ptr),
                    .address = if (graph.node(write.struct_ptr).content == .address_of) write.struct_ptr else null,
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
            const root = StorageOperand.fromPlace(graph, array);
            return .{
                .target = if (root == .indirect) root else .{ .indirect = array },
                .selection = .{ .index = index },
                .value = value,
            };
        }

        fn callProjection(graph: *const Graph.GlobalSemanticGraph, site: Site) CallProjection {
            // Moving a call result selects its output directly. Moving a
            // place must still consume the source and its cleanup evidence.
            const outer = graph.node(site).content;
            const candidate = if (outer == .move_value) outer.move_value else site;
            const node = graph.node(candidate).content;
            const projection: CallProjection = if (node == .struct_field_access)
                .{ .site = node.struct_field_access.value, .index = node.struct_field_access.field_index }
            else
                .{ .site = candidate };
            if (candidate == site) return projection;
            return switch (graph.node(projection.site).content) {
                .function_call, .virtual_call => projection,
                else => .{ .site = site },
            };
        }

        const ValueWrite = struct { target: u32, operand: Site, kind: ValueFact, binding: ?Graph.GlobalBindingId = null, field: ?[]const Projection = null };

        fn captureWrite(captures: *const std.AutoHashMapUnmanaged(Site, u32), operand: Site, kind: ValueFact) ?ValueWrite {
            return .{ .target = captures.get(operand) orelse return null, .operand = operand, .kind = kind };
        }

        fn writableFact(graph: *const Graph.GlobalSemanticGraph, ty: Graph.GlobalTypeId) ValueFact {
            const layout = value_shape.transport(graph, ty);
            if (layout.copiesObservations()) return .reference;
            if (layout.movesOwner()) return .owner;
            return valueFact(graph, ty).?;
        }

        fn valueWrite(allocator: std.mem.Allocator, graph: *const Graph.GlobalSemanticGraph, block: @import("structured_flow.zig").Flow.Block, locals: *const std.AutoHashMapUnmanaged(Graph.GlobalBindingId, u32), ports: []const Property, values: []const FlowPublication.Port) !?ValueWrite {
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
                    const base = graph.node(current).content;
                    if (base == .function_call and field.field_index == 0 and
                        graph.function(base.function_call.callee).output.len == 1) continue;
                    try path.reverse.append(path.allocator, .{ .field = field.field_index });
                }
            }
            return current;
        }

        fn fieldWrite(allocator: std.mem.Allocator, graph: *const Graph.GlobalSemanticGraph, base: Site, field_index: u32, ty: Graph.GlobalTypeId, value: Site, locals: *const std.AutoHashMapUnmanaged(Graph.GlobalBindingId, u32), ports: []const Property, values: []const FlowPublication.Port) !?ValueWrite {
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
                if (port.property.kind != key and !(record and port.property.kind == .occupancy)) continue;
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

    pub const FlowPublication = struct {
        pub const Port = struct {
            binding: @import("../global/graph.zig").GlobalBindingId,
            property: Property,
            projections: []const Projection = &.{},
            stored_observation: bool = false,

            fn privatePosition(self: Port) bool {
                return self.projections.len != 0 and Property.isLexicalRegion(self.property.region) and
                    (self.property.kind == .generation or self.property.kind == .occupancy);
            }

            fn placeRoot(layout: []const Port, region: u32) ?Port {
                const kind: Property.Kind = if (Property.isLexicalRegion(region)) .occupancy else .generation;
                for (layout) |port| {
                    if (port.property.region == region and port.property.kind == kind and port.projections.len == 0) return port;
                }
                return null;
            }

            // Express a field relative to the selected place, skipping
            // the pointer slot when a parameter denotes its referent.
            fn relativeTo(self: Port, prefix: []const Projection) ?[]const Projection {
                if (self.projections.len < prefix.len or !sameProjectionPath(self.projections[0..prefix.len], prefix)) return null;
                return self.projections[prefix.len..];
            }

            fn ownedPath(self: Port, binding: Graph.GlobalBindingId, indirect: bool) ?[]const Projection {
                if (self.binding != binding or self.property.kind != .value_custody) return null;
                if (indirect and (self.projections.len < 2 or self.projections[0] != .dereference)) return null;
                if (self.projections.len == 0) return null;
                return self.projections[@intFromBool(indirect)..];
            }
        };

        // The native ABI erases both buffer types. Preserve them even when
        // reduction removes every read of the payload.
        worker: ?struct { input: Graph.GlobalTypeId, output: ?Graph.GlobalTypeId } = null,
        // Indexed in the same order as every alternative's interface.
        inputs: []const Port,
        paths: std.heap.ArenaAllocator,
        results: []const Graph.GlobalBindingId,
        outputs: []const Port,
        effects: EffectSummary.Closure,
        diagnostic_sites: []DiagnosticSite,

        fn permitsEnclosingFootprint(self: *const FlowPublication, allocator: std.mem.Allocator, graph: *const Graph.GlobalSemanticGraph, name: Graph.StringRange) !bool {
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
                }
            }
            for (self.effects.effects.items) |*effect| {
                if (!effect.requiresOnlyAccess(&writable)) return false;
                if (try effect.exportsAnyInput(allocator, &widened)) return false;
                if (!effect.has_normal_exit) continue;
                for (0..self.inputs.len) |index| if (!effect.exitPreservesEntry(index)) return false;
            }
            return true;
        }

        fn constructedPort(allocator: std.mem.Allocator, effect: *const EffectSummary, port: Port, coordinate: usize) !bool {
            return switch (port.property.kind) {
                .local_control, .value_occupied => effect.exitIsBooleanConstant(coordinate, true),
                .value_custody => port.projections.len == 0 and try effect.exitProvesFreshCustody(allocator, coordinate, null),
                .reference_origin, .generation_snapshot => effect.exitIsAbsentObservation(coordinate),
                .backing_valid => effect.exitIsBooleanConstant(coordinate, false),
                else => false,
            };
        }

        /// Certify that every normal return forwards the same complete
        /// owner, including the observations of each represented field.
        pub fn provesExactMovedInput(self: *const FlowPublication, source: Graph.GlobalBindingId) bool {
            return self.results.len == 1 and self.provesForwardedResult(self.results[0], source);
        }

        pub fn provesExactReference(self: *const FlowPublication, result: Graph.GlobalBindingId, source: Graph.GlobalBindingId) bool {
            const origin = self.exactReferenceSource(result) orelse return false;
            return origin.binding == source and origin.projections.len == 0;
        }

        pub fn exactReferenceSource(self: *const FlowPublication, result: Graph.GlobalBindingId) ?Port {
            return self.exactReferenceSourceAt(result, &.{});
        }

        fn sameProjectionPath(left: []const Projection, right: []const Projection) bool {
            if (left.len != right.len) return false;
            for (left, right) |a, b| if (!a.eql(b)) return false;
            return true;
        }

        pub fn exactReferenceSourceAt(self: *const FlowPublication, result: Graph.GlobalBindingId, path: []const Projection) ?Port {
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

        fn forwardedPort(self: *const FlowPublication, effect: *const EffectSummary, coordinate: usize, kind: Property.Kind) ?Port {
            const named = if (kind == .reference_origin) effect.exitStorageCoordinate(coordinate) else null;
            const entry = named orelse effect.exitEntryCoordinate(coordinate) orelse return null;
            if (entry >= self.inputs.len) return null;
            const incoming = self.inputs[entry];
            if (incoming.property.kind != if (named != null) Property.Kind.generation else kind) return null;
            return incoming;
        }

        fn provesForwardedResult(self: *const FlowPublication, result: Graph.GlobalBindingId, source: Graph.GlobalBindingId) bool {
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

        pub fn deinit(self: *FlowPublication, allocator: std.mem.Allocator) void {
            self.effects.deinit(allocator);
            allocator.free(self.inputs);
            allocator.free(self.outputs);
            self.paths.deinit();
            allocator.free(self.diagnostic_sites);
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

    effect: EffectSummary,
    diagnostic_sites: []DiagnosticSite,

    pub fn init(allocator: std.mem.Allocator, summary: *const relocation.RelocationSummary) !ReducedRelocations {
        var cache: Cache = .empty;
        defer deinitCache(allocator, &cache);
        return compile(allocator, summary, &cache);
    }

    const InstructionStream = struct {
        operations: []const relocation.RelocationSummary.Operation,
        sites: *Sites,
        index: usize,
        operation_site: ?Site = null,
        instructions: ?semantics.Instructions = null,
        offset: usize = 0,

        pub fn next(self: *InstructionStream, allocator: std.mem.Allocator) !?effect_instruction.Instruction {
            if (self.instructions == null or self.offset == self.instructions.?.len) {
                if (self.index == self.operations.len) return null;
                const operation = self.operations[self.index];
                const elementary = operation.elementary() orelse return null;
                self.operation_site = elementary.site;
                self.instructions = elementary.instructions;
                self.index += 1;
                self.offset = 0;
            }
            var instruction = self.instructions.?.storage[self.offset];
            self.offset += 1;
            if (instruction.diagnostic) |diagnostic| {
                instruction.diagnostic = try recordDiagnostic(allocator, self.sites, self.operation_site, @intFromEnum(diagnostic));
            }
            return instruction;
        }
    };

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
            if (site.call == null) site.call = self.call;
            return internSite(allocator, self.sites, site);
        }
    };

    fn bindCall(allocator: std.mem.Allocator, callee: *const ReducedRelocations, prefix: ?*const EffectSummary, mapping: []const relocation.Region, ports: []const Property, call_site: ?Site, sites: *Sites) !EffectSummary {
        const width = try std.math.mul(usize, mapping.len, region_width);
        var context: DiagnosticProjection = .{ .sites = sites, .source_sites = callee.diagnostic_sites, .call = call_site };
        const diagnostics: ?EffectSummary.DiagnosticBinding = if (callee.diagnostic_sites.len == 0)
            null
        else
            .{ .context = &context, .resolve = DiagnosticProjection.resolve };

        var inline_binding: [24]u32 = undefined;
        const binding = if (width <= inline_binding.len) inline_binding[0..width] else try allocator.alloc(u32, width);
        defer if (width > inline_binding.len) allocator.free(binding);
        for (mapping, 0..) |region, index| {
            const start = try std.math.mul(u32, @intFromEnum(region), region_width);
            for (binding[index * region_width ..][0..region_width], 0..) |*slot, offset|
                slot.* = try std.math.add(u32, start, @intCast(offset));
        }
        // The prefix already lives in this function's coordinates.
        const interface = if (prefix) |prior| prior.ports else ports;
        return callee.effect.composeBound(allocator, interface, binding, prefix, diagnostics);
    }

    fn deinitCache(allocator: std.mem.Allocator, cache: *Cache) void {
        var entries = cache.valueIterator();
        while (entries.next()) |entry| {
            entry.*.deinit(allocator);
            allocator.destroy(entry.*);
        }
        cache.deinit(allocator);
    }

    fn publishCached(allocator: std.mem.Allocator, summary: *const relocation.RelocationSummary, cache: *Cache) anyerror!*const ReducedRelocations {
        if (cache.get(summary)) |publication| return publication;
        const publication = try allocator.create(ReducedRelocations);
        errdefer allocator.destroy(publication);
        publication.* = try compile(allocator, summary, cache);
        errdefer publication.deinit(allocator);
        try cache.put(allocator, summary, publication);
        return publication;
    }

    fn compile(allocator: std.mem.Allocator, summary: *const relocation.RelocationSummary, cache: *Cache) anyerror!ReducedRelocations {
        var sites: Sites = .empty;
        defer sites.deinit(allocator);
        const ports = try allocator.alloc(Property, try std.math.mul(usize, summary.formals.len, region_width));
        defer allocator.free(ports);
        for (0..summary.formals.len) |region| {
            const id = std.math.cast(u32, region) orelse return error.InvalidInterface;
            ports[region * region_width ..][0..region_width].* = semantics.regionPorts(id);
        }
        const operations = summary.operations.items;
        var result = if (summary.backedge_start) |start| loop: {
            var prefix = try compileSequence(allocator, operations[0..start], ports, &sites, cache);
            defer prefix.deinit(allocator);
            if (!prefix.has_normal_exit) break :loop prefix.share();
            var body = try compileSequence(allocator, operations[start..], ports, &sites, cache);
            defer body.deinit(allocator);
            var closed = try body.repeatForever(allocator);
            defer closed.deinit(allocator);
            break :loop try prefix.then(allocator, &closed);
        } else try compileSequence(allocator, operations, ports, &sites, cache);
        errdefer result.deinit(allocator);
        const live_sites = try compactDiagnostics(allocator, (&result)[0..1], sites.keys());
        return .{ .effect = result, .diagnostic_sites = live_sites };
    }

    fn compileSequence(allocator: std.mem.Allocator, operations: []const relocation.RelocationSummary.Operation, ports: []const Property, sites: *Sites, cache: *Cache) anyerror!EffectSummary {
        var result: ?EffectSummary = null;
        errdefer if (result) |*effect| effect.deinit(allocator);
        var index: usize = 0;
        while (index < operations.len) {
            if (result) |effect| {
                if (!effect.has_normal_exit) break;
            }
            var next = switch (operations[index]) {
                else => elementary: {
                    var stream: InstructionStream = .{
                        .operations = operations,
                        .sites = sites,
                        .index = index,
                    };
                    const effect = try EffectSummary.publishInstructions(allocator, ports, &stream);
                    index = stream.index;
                    break :elementary effect;
                },
                .call => |call| {
                    index += 1;
                    const callee = try publishCached(allocator, call.summary, cache);
                    const bound = try bindCall(allocator, callee, if (result) |*prefix| prefix else null, call.mapping, ports, call.site, sites);
                    if (result) |*prefix| prefix.deinit(allocator);
                    result = bound;
                    continue;
                },
            };
            if (result) |*prefix| {
                defer next.deinit(allocator);
                const composed = try prefix.then(allocator, &next);
                prefix.deinit(allocator);
                result = composed;
            } else {
                result = next;
            }
        }
        return result orelse try EffectSummary.publishIdentity(allocator, ports);
    }

    pub fn deinit(self: *ReducedRelocations, allocator: std.mem.Allocator) void {
        self.effect.deinit(allocator);
        allocator.free(self.diagnostic_sites);
    }

    pub fn evaluate(self: *const ReducedRelocations, allocator: std.mem.Allocator, occupancy: []bool, writable: []const bool, observations: []bool) !bool {
        return try self.evaluateDiagnostic(allocator, occupancy, writable, observations) == null;
    }

    pub fn evaluateMapped(self: *const ReducedRelocations, allocator: std.mem.Allocator, regions: []const relocation.Region, occupancy: []bool, writable: []const bool, observations: []bool) !bool {
        return try self.evaluateWithMapping(allocator, regions, occupancy, writable, observations) == null;
    }

    pub fn evaluateMappedDiagnostic(self: *const ReducedRelocations, allocator: std.mem.Allocator, regions: []const relocation.Region, occupancy: []bool, writable: []const bool, observations: []bool) !?u32 {
        const diagnostic = try self.evaluateWithMapping(allocator, regions, occupancy, writable, observations);
        return if (diagnostic) |origin| @intFromEnum(origin) else null;
    }

    pub fn evaluateDiagnostic(self: *const ReducedRelocations, allocator: std.mem.Allocator, occupancy: []bool, writable: []const bool, observations: []bool) !?u32 {
        const diagnostic = try self.evaluateWithMapping(allocator, null, occupancy, writable, observations);
        return if (diagnostic) |origin| @intFromEnum(origin) else null;
    }

    fn evaluateWithMapping(self: *const ReducedRelocations, allocator: std.mem.Allocator, regions: ?[]const relocation.Region, occupancy: []bool, writable: []const bool, observations: []bool) !?DiagnosticId {
        const width = self.effect.ports.len;
        const formals = width / region_width;
        if ((if (regions) |bindings| bindings.len else occupancy.len) != formals or
            occupancy.len != writable.len or occupancy.len != observations.len) return error.InvalidInterface;
        const mapping = try allocator.alloc(u32, width);
        defer allocator.free(mapping);
        const input = try allocator.alloc(EffectSummary.Value, width);
        defer allocator.free(input);
        const output = try allocator.alloc(EffectSummary.Value, width);
        defer allocator.free(output);
        for (0..formals) |formal| {
            const region = if (regions) |bindings| @intFromEnum(bindings[formal]) else @as(u32, @intCast(formal));
            if (region >= occupancy.len) return error.InvalidInterface;
            @memset(mapping[formal * region_width ..][0..region_width], region);
            input[formal * region_width ..][0..region_width].* = .{
                .{ .boolean = occupancy[region] },
                .{ .boolean = writable[region] },
                .{ .generation = .{ .invocation = 0, .name = region } },
                .{ .custody = if (occupancy[region]) region else null },
            };
        }
        switch (self.effect.execute(mapping, input, output, 1)) {
            .failure => |diagnostic| return diagnostic,
            .disabled => return error.NoNormalExit,
            .normal => {},
        }
        for (0..formals) |formal| {
            const region = mapping[formal * region_width];
            occupancy[region] = output[formal * region_width].boolean;
            const generation = formal * region_width + 2;
            observations[region] = observations[region] and
                std.meta.eql(input[generation].generation, output[generation].generation);
        }
        return null;
    }
};

test "sparse compositional graph reuses reduced effects in a repeated relocation call graph" {
    const allocator = std.testing.allocator;
    const formals = [_]@import("../global/graph.zig").GlobalBindingId{ @enumFromInt(0), @enumFromInt(1) };
    const binding = [_]relocation.Region{ @enumFromInt(0), @enumFromInt(1) };
    var summaries = [_]relocation.RelocationSummary{.{ .formals = &formals }} ** 13;
    defer for (&summaries) |*summary| summary.operations.deinit(allocator);
    try summaries[0].operations.append(allocator, .{ .move = .{ .regions = binding } });
    try summaries[0].operations.append(allocator, .{ .move = .{ .regions = .{ binding[1], binding[0] } } });
    for (1..summaries.len) |index| {
        for (0..2) |site| try summaries[index].operations.append(allocator, .{
            .call = .{
                .summary = &summaries[index - 1],
                .mapping = &binding,
                .site = @enumFromInt(index * 2 + site),
            },
        });
    }
    var retained: [4]usize = undefined;
    for ([_]usize{ 0, 1, 6, 12 }, &retained) |depth, *bytes| {
        var tracker = std.testing.FailingAllocator.init(allocator, .{});
        const gpa = tracker.allocator();
        {
            var reduced = try ReducedRelocations.init(gpa, &summaries[depth]);
            defer reduced.deinit(gpa);
            try std.testing.expect(tracker.allocations < 400);
            bytes.* = tracker.allocated_bytes - tracker.freed_bytes;
            var occupancy = [2]bool{ true, false };
            var observations = [2]bool{ true, true };
            try std.testing.expect(try reduced.evaluate(allocator, &occupancy, &.{ true, true }, &observations));
            try std.testing.expectEqual([2]bool{ true, false }, occupancy);
            try std.testing.expectEqual([2]bool{ false, false }, observations);
        }
        try std.testing.expectEqual(tracker.allocated_bytes, tracker.freed_bytes);
    }
    try std.testing.expect(retained[1] <= retained[0]);
    try std.testing.expectEqual(retained[1], retained[2]);
    try std.testing.expectEqual(retained[1], retained[3]);
}

test "sparse compositional graph publishes only reachable relocation diagnostics" {
    const allocator = std.testing.allocator;
    var summary: relocation.RelocationSummary = .{ .formals = &.{@enumFromInt(0)} };
    defer summary.operations.deinit(allocator);
    for (0..256) |site| {
        try summary.operations.append(allocator, .{
            .invalidate = .{ .region = @enumFromInt(0), .site = @enumFromInt(site) },
        });
    }
    var publication = try ReducedRelocations.init(allocator, &summary);
    defer publication.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), publication.diagnostic_sites.len);
    for (publication.diagnostic_sites) |site| try std.testing.expectEqual(@as(?ReducedRelocations.Site, @enumFromInt(0)), site.operation);
}

test "sparse compositional graph retains failures after the first backedge" {
    const allocator = std.testing.allocator;
    const source: relocation.Region = @enumFromInt(0);
    const destination: relocation.Region = @enumFromInt(1);
    var summary: relocation.RelocationSummary = .{
        .formals = &.{ @enumFromInt(0), @enumFromInt(1) },
        .backedge_start = 0,
        .has_normal_exit = false,
    };
    defer summary.operations.deinit(allocator);
    try summary.operations.append(allocator, .{
        .move = .{ .regions = .{ source, destination }, .site = @enumFromInt(0) },
    });

    var one_iteration = summary;
    one_iteration.backedge_start = null;
    one_iteration.has_normal_exit = true;
    var body = try ReducedRelocations.init(allocator, &one_iteration);
    defer body.deinit(allocator);
    var loop = try ReducedRelocations.init(allocator, &summary);
    defer loop.deinit(allocator);

    var occupancy = [2]bool{ true, false };
    var observations = [2]bool{ true, true };
    try std.testing.expect(try body.evaluate(allocator, &occupancy, &.{ true, true }, &observations));
    try std.testing.expectEqual([2]bool{ false, true }, occupancy);
    occupancy = .{ true, false };
    observations = .{ true, true };
    const violation = (try loop.evaluateDiagnostic(allocator, &occupancy, &.{ true, true }, &observations)).?;
    try std.testing.expectEqual(semantics.source_occupancy_step, loop.diagnostic_sites[violation].step);
    try std.testing.expectEqual([2]bool{ true, false }, occupancy);
    try std.testing.expectEqual([2]bool{ true, true }, observations);
}

test "compositional alternatives share one diagnostic identity without conflating call sites or obligations" {
    const R = ReducedRelocations;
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

test "compositional custody claims cover each assignment exactly once" {
    const Place = ReducedRelocations.Publisher.BorrowedPlace;
    const allocator = std.testing.allocator;
    var bits: std.ArrayList(bool) = .empty;
    defer bits.deinit(allocator);
    // Each of two controls may be absent, false or true. Compare every
    // subset of the nine guards against four independent concrete runs.
    for (0..512) |subset| {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        var place: Place = .{ .binding = @enumFromInt(0), .writable = true };
        var hits = [_]usize{0} ** 4;
        var disjoint = true;
        for (0..9) |guard| {
            if (subset & (@as(usize, 1) << @intCast(guard)) == 0) continue;
            var decisions: EffectSummary.BoundView.Decisions = .{};
            for ([_]usize{ guard % 3, guard / 3 }, 0..) |digit, port| {
                if (digit != 0) try decisions.path.append(arena.allocator(), .{ .port = @intCast(port), .yes = digit == 2 });
            }
            place.claim(arena.allocator(), &decisions) catch |err| switch (err) {
                error.UnsupportedBody => disjoint = false,
                else => return err,
            };
            for (&hits, 0..) |*count, assignment| {
                const x = guard % 3;
                const y = guard / 3;
                if ((x == 0 or x == 1 + assignment % 2) and (y == 0 or y == 1 + assignment / 2)) count.* += 1;
            }
        }
        try std.testing.expectEqual(std.mem.allEqual(usize, &hits, 1), disjoint and try place.covered(allocator, &bits));
    }
}
