//! Exact reference transfers from the specialized semantic graph.
const std = @import("std");
const graph = @import("../global/graph.zig");
const types = @import("../global/types.zig");
const slots = @import("finite_slots.zig");
const Flow = @import("structured_flow.zig").Flow;

pub const ReferenceSlot = struct {
    binding: graph.GlobalBindingId,
    receiver: usize,
};

pub const StorageSlot = struct {
    binding: graph.GlobalBindingId,
    region: usize,
    /// Generation producer for the binding's current storage.
    producer: usize,
    pattern_scope: ?graph.GlobalBlockId = null,
};

/// Assign one slot and one storage producer per supported lexical binding.
/// The caller owns the arena that retains the frame and lowered edges.
pub const LexicalFrame = struct {
    resolver: Resolver,
    layout: slots.Slots.Layout,
    inputs: usize,
    outputs: usize,
    external: []const ExternalReference,

    const ExternalReference = struct { receiver: usize, region: usize };

    pub const SignatureGap = struct {
        binding: graph.GlobalBindingId,
        output: bool,
        reason: enum { type, initializer, duplicate_binding },
    };

    pub fn buildFunction(allocator: std.mem.Allocator, semantic: *const graph.GlobalSemanticGraph, flow: Flow, function: graph.Function, gap: ?*SignatureGap) !LexicalFrame {
        const inputs = semantic.binding_refs.items[function.input_bindings.start..][0..function.input_bindings.len];
        const outputs = semantic.binding_refs.items[function.output_bindings.start..][0..function.output_bindings.len];
        return buildFrame(allocator, semantic, flow, inputs, outputs, gap);
    }

    pub fn entry(self: LexicalFrame, allocator: std.mem.Allocator) !slots.Slots {
        const state = try slots.Slots.initEntry(allocator, self.layout);
        errdefer state.deinit(allocator);
        for (0..self.inputs) |slot| state.initialization[slot] = .{ .initialized = true };
        for (self.resolver.storage[self.inputs..][0..self.outputs]) |output| {
            if (self.resolver.semantic.binding(output.binding).initialization != null)
                state.initialization[output.region] = .{ .initialized = true };
        }
        for (self.external) |reference| {
            state.initialization[reference.region] = .{ .initialized = true };
            try state.observeReference(reference.receiver, reference.region, reference.region);
        }
        return state;
    }

    pub fn checkOutputs(self: LexicalFrame, flow: Flow, headers: []const ?slots.Slots) !void {
        for ([_]?usize{ flow.normal_exit, flow.return_exit }) |exit| {
            const state = headers[exit orelse continue] orelse continue;
            for (state.initialization[self.inputs..][0..self.outputs]) |output| {
                if (!output.definitelyInitialized()) return error.UnprovedObservation;
            }
        }
    }

    pub fn build(allocator: std.mem.Allocator, semantic: *const graph.GlobalSemanticGraph, flow: Flow) !LexicalFrame {
        return buildFrame(allocator, semantic, flow, &.{}, &.{}, null);
    }

    fn buildFrame(
        allocator: std.mem.Allocator,
        semantic: *const graph.GlobalSemanticGraph,
        flow: Flow,
        inputs: []const graph.GlobalBindingId,
        outputs: []const graph.GlobalBindingId,
        gap: ?*SignatureGap,
    ) !LexicalFrame {
        var storage: std.ArrayList(StorageSlot) = .empty;
        var references: std.ArrayList(ReferenceSlot) = .empty;
        var regions: std.ArrayList(usize) = .empty;
        var seen: std.AutoHashMapUnmanaged(graph.GlobalBindingId, void) = .empty;
        defer seen.deinit(allocator);
        for ([_][]const graph.GlobalBindingId{ inputs, outputs }, 0..) |bindings, kind| {
            for (bindings) |id| {
                const binding = semantic.binding(id);
                const ty = semantic.semanticType(binding.ty);
                const reason: ?@FieldType(SignatureGap, "reason") = reason: {
                    if (!isPlainValue(semantic, binding.ty) and
                        !(kind == 0 and ty == .pointer and ty.pointer.mutability != .concurrent and
                            (isPlainScalar(semantic, ty.pointer.child) or types.fields(semantic, ty.pointer.child) != null)))
                        break :reason .type;
                    if (kind == 1) {
                        if (binding.initialization) |initializer| {
                            if (!isScalarLiteral(semantic.node(initializer))) break :reason .initializer;
                        }
                    }
                    if ((try seen.getOrPut(allocator, id)).found_existing) break :reason .duplicate_binding;
                    break :reason null;
                };
                if (reason) |why| {
                    if (gap) |out| out.* = .{ .binding = id, .output = kind == 1, .reason = why };
                    return error.UnsupportedFiniteSignature;
                }
                const index = storage.items.len;
                try storage.append(allocator, .{ .binding = id, .region = index, .producer = index });
                try regions.append(allocator, index);
                if (ty == .pointer) try references.append(allocator, .{ .binding = id, .receiver = index });
            }
        }
        var scopes: std.AutoHashMapUnmanaged(graph.GlobalBlockId, void) = .empty;
        defer scopes.deinit(allocator);
        for (flow.blocks) |block| {
            if (block.action != .leave_scope) continue;
            const scope = block.action.leave_scope;
            if ((try scopes.getOrPut(allocator, scope)).found_existing) continue;
            for (scopeNodes(semantic, scope)) |id| {
                const content = semantic.node(id).content;
                if (content != .binding_declaration) continue;
                const binding = content.binding_declaration;
                if ((try seen.getOrPut(allocator, binding)).found_existing) return error.UnsupportedFiniteGraphAction;
                const ty = semantic.semanticType(semantic.binding(binding).ty);
                const index = storage.items.len;
                try storage.append(allocator, .{ .binding = binding, .region = index, .producer = index });
                try regions.append(allocator, index);
                switch (ty) {
                    .pointer => try references.append(allocator, .{ .binding = binding, .receiver = index }),
                    .builtin => if (!isPlainScalar(semantic, semantic.binding(binding).ty)) return error.UnsupportedFiniteGraphAction,
                    else => if (!isPlainValue(semantic, semantic.binding(binding).ty)) return error.UnsupportedFiniteGraphAction,
                }
            }
        }
        for (flow.blocks) |block| {
            if (block.action != .switch_case) continue;
            const selected = block.action.switch_case;
            const case = semantic.switch_cases.items[@intFromEnum(selected.case)];
            const binding = case.payload_binding orelse continue;
            const subject = semantic.switches.items[@intFromEnum(selected.selection)].expression;
            const subject_type = semantic.node(subject).ty orelse return error.UnsupportedFiniteGraphAction;
            if (!isPlainChoice(semantic, subject_type) or case.payload_mode != .value or
                !isPlainValue(semantic, semantic.binding(binding).ty))
                return error.UnsupportedFiniteGraphAction;
            if ((try seen.getOrPut(allocator, binding)).found_existing) return error.UnsupportedFiniteGraphAction;
            const slot = storage.items.len;
            try storage.append(allocator, .{ .binding = binding, .region = slot, .producer = slot, .pattern_scope = case.body });
            try regions.append(allocator, slot);
        }
        var external: std.ArrayList(ExternalReference) = .empty;
        var unknown_overlaps: std.ArrayList(usize) = .empty;
        for (references.items) |reference| {
            if (reference.receiver >= inputs.len) continue;
            const region = regions.items.len;
            try external.append(allocator, .{ .receiver = reference.receiver, .region = region });
            try regions.append(allocator, region);
            try unknown_overlaps.append(allocator, region);
        }
        const tracked_output: ?TrackedOutput = if (outputs.len == 1 and isPlainChoice(semantic, semantic.binding(outputs[0]).ty))
            .{ .binding = outputs[0], .variants = types.variants(semantic, semantic.binding(outputs[0]).ty).? }
        else
            null;
        return .{
            .resolver = .{ .semantic = semantic, .allocator = allocator, .references = references.items, .storage = storage.items, .tracked_output = tracked_output },
            .layout = .{
                .slots = regions.items.len,
                .producers = regions.items.len,
                .reference_regions = regions.items,
                .unknown_overlaps = unknown_overlaps.items,
                .choice_tests = if (tracked_output) |output| output.variants.len else 0,
            },
            .inputs = inputs.len,
            .outputs = outputs.len,
            .external = external.items,
        };
    }
};

fn isPlainScalar(semantic: *const graph.GlobalSemanticGraph, ty: graph.GlobalTypeId) bool {
    const shape = semantic.semanticType(ty);
    return shape == .builtin and switch (shape.builtin) {
        .Bool,
        .Int8,
        .Int16,
        .Int32,
        .Int64,
        .UIntNative,
        .UInt8,
        .UInt16,
        .UInt32,
        .UInt64,
        .Float16,
        .Float32,
        .Float64,
        => true,
        else => false,
    };
}

pub fn isPlainValue(semantic: *const graph.GlobalSemanticGraph, ty: graph.GlobalTypeId) bool {
    return isPlainScalar(semantic, ty) or isPlainRecord(semantic, ty) or isPlainChoice(semantic, ty);
}

fn isPlainChoice(semantic: *const graph.GlobalSemanticGraph, ty: graph.GlobalTypeId) bool {
    const variants = types.variants(semantic, ty) orelse return false;
    if (types.hasDestructor(semantic, ty)) return false;
    for (semantic.variants.items[variants.start..][0..variants.len]) |variant| {
        if (variant.payload_type) |payload| {
            if (!types.isBuiltin(semantic, payload, .Void) and !isPlainValue(semantic, payload)) return false;
        }
    }
    return true;
}

fn isPlainRecord(semantic: *const graph.GlobalSemanticGraph, ty: graph.GlobalTypeId) bool {
    const shape = semantic.semanticType(ty);
    const layout = switch (shape) {
        .structural => |record| record.layout,
        .nominal => |declaration| semantic.typeDefinition(declaration).struct_layout,
        .generic => if (types.genericInstance(semantic, ty)) |instance| switch (instance.shape) {
            .structure => |record| record.layout,
            else => return false,
        } else return false,
        else => return false,
    };
    if (layout != .regular or types.hasDestructor(semantic, ty)) return false;
    const fields = types.fields(semantic, ty) orelse return false;
    for (semantic.fields.items[fields.start..][0..fields.len]) |field| {
        if (!isPlainValue(semantic, field.ty)) return false;
    }
    return true;
}

fn isScalarLiteral(node: graph.Node) bool {
    return switch (node.content) {
        .bool_literal, .int_literal, .float_literal => true,
        else => false,
    };
}

fn scopeNodes(semantic: *const graph.GlobalSemanticGraph, block: graph.GlobalBlockId) []const graph.GlobalNodeId {
    const nodes = semantic.blocks.items[@intFromEnum(block)].nodes;
    return semantic.node_refs.items[nodes.start..][0..nodes.len];
}

/// The frame builder assigns slots and certifies entry referents.
/// The solver tracks subsequent reference values and checks their use.
const TrackedOutput = struct {
    binding: graph.GlobalBindingId,
    variants: graph.VariantRange,
};

pub const CallProof = struct {
    may_return: bool,
    first_variant: u32 = 0,
    outcome_masks: []const u2 = &.{},

    /// Publish only after the body and its normal outputs pass validation.
    pub fn fromHeaders(allocator: std.mem.Allocator, frame: LexicalFrame, flow: Flow, headers: []const ?slots.Slots) !CallProof {
        const explicit = if (flow.return_exit) |exit| headers[exit] else null;
        const normal = headers[flow.normal_exit];
        var result: CallProof = .{ .may_return = explicit != null or normal != null };
        if (!result.may_return) return result;
        const output = frame.resolver.tracked_output orelse return result;
        const masks = try allocator.alloc(u2, output.variants.len);
        for (masks, 0..) |*mask, index| {
            mask.* = if (explicit) |state| state.choicePossibilities(index) else 0;
            if (normal) |state| mask.* |= state.choicePossibilities(index);
        }
        result.first_variant = output.variants.start;
        result.outcome_masks = masks;
        return result;
    }
};

pub const VerifiedCalls = std.AutoHashMapUnmanaged(graph.GlobalFunctionId, CallProof);

pub const Resolver = struct {
    semantic: *const graph.GlobalSemanticGraph,
    allocator: std.mem.Allocator,
    references: []const ReferenceSlot,
    storage: []const StorageSlot = &.{},
    tracked_output: ?TrackedOutput = null,
    /// Published only after checking a body under the entry assumptions.
    verified: ?*const VerifiedCalls = null,

    pub fn resolve(self: Resolver, _: usize, action: Flow.Block.Action, edge: Flow.Edge) !Flow.ResolvedEdge {
        const expression = switch (action) {
            .none => return .{},
            .switch_value => |id| {
                const selection = self.semantic.switches.items[@intFromEnum(id)];
                return self.readChoice(selection.expression);
            },
            .switch_case => |selected| {
                const case = self.semantic.switch_cases.items[@intFromEnum(selected.case)];
                const selection = self.semantic.switches.items[@intFromEnum(selected.selection)];
                const mask = self.choicePossibilities(selection.expression, case.variant);
                const desired: u2 = if (edge.outcome == .matched) 1 else 2;
                if (mask & desired == 0) return .{ .may_return = false };
                const binding = case.payload_binding orelse return .{};
                if (edge.outcome != .matched) return .{};
                if (case.payload_mode != .value) return error.UnsupportedFiniteGraphAction;
                const storage = try self.storageSlot(binding);
                if (storage.pattern_scope != case.body) return error.UnsupportedFiniteGraphAction;
                return self.operations(&.{
                    .{ .produce = storage.producer },
                    .{ .initialize_plain = storage.region },
                });
            },
            .leave_scope => |block| return self.leaveScope(block),
            .statement => |statement| statement,
            .condition => |condition| condition.expression,
        };
        return switch (self.semantic.node(expression).content) {
            .function_call => |invocation| if (action == .statement and invocation.callee_value == null)
                self.call(invocation.callee, invocation.input)
            else if (action == .condition)
                self.readScalar(expression)
            else
                error.UnsupportedFiniteGraphAction,
            .binding_use, .struct_field_access, .binary_operation, .comparison => if (action == .condition)
                self.readScalar(expression)
            else
                error.UnsupportedFiniteGraphAction,
            .return_statement => |ret| if (ret.expression == null and ret.cleanup.len == 0)
                .{}
            else
                error.UnsupportedFiniteGraphAction,
            .abort_statement => .{},
            .binding_declaration => |binding| if (action == .statement)
                self.declare(binding)
            else
                error.UnsupportedFiniteGraphAction,
            .dereference => |dereference| if (isPlainScalar(self.semantic, dereference.ty))
                self.read(dereference.pointer)
            else
                error.UnsupportedFiniteGraphAction,
            .struct_field_store => |store_node| if (action == .statement)
                self.storeField(store_node.struct_ptr, store_node.field_index, store_node.value)
            else
                error.UnsupportedFiniteGraphAction,
            .pointer_assignment => |assignment| if (action == .statement)
                self.store(assignment.pointer, assignment.value, assignment.cleanup_target != null)
            else
                error.UnsupportedFiniteGraphAction,
            .assignment => |assignment| if (action == .statement)
                self.assign(assignment.binding, assignment.value)
            else
                error.UnsupportedFiniteGraphAction,
            else => error.UnsupportedFiniteGraphAction,
        };
    }

    fn choicePossibilities(self: Resolver, expression: graph.GlobalNodeId, variant: graph.GlobalVariantId) u2 {
        const index = @intFromEnum(variant);
        return switch (self.semantic.node(expression).content) {
            .choice_literal => |literal| blk: {
                const variants = types.variants(self.semantic, literal.choice_type) orelse break :blk 3;
                if (index < variants.start or index - variants.start >= variants.len) break :blk 3;
                break :blk if (literal.variant == variant) 1 else 2;
            },
            .function_call => |invocation| blk: {
                if (invocation.callee_value != null) break :blk 3;
                const proofs = self.verified orelse break :blk 3;
                const proof = proofs.get(invocation.callee) orelse break :blk 3;
                if (index < proof.first_variant or index - proof.first_variant >= proof.outcome_masks.len) break :blk 3;
                break :blk proof.outcome_masks[index - proof.first_variant];
            },
            else => 3,
        };
    }

    fn call(self: Resolver, callee: graph.GlobalFunctionId, input: graph.GlobalNodeId) anyerror!Flow.ResolvedEdge {
        const function = self.semantic.function(callee);
        if (function.body == null or function.safety_primitive != .none or
            function.flags.is_c_abi or function.flags.is_once)
            return error.UnsupportedFiniteGraphAction;
        const outputs = function.output_bindings;
        for (self.semantic.binding_refs.items[outputs.start..][0..outputs.len]) |output| {
            if (!isPlainValue(self.semantic, self.semantic.binding(output).ty)) return error.UnsupportedFiniteGraphAction;
        }
        const arguments = self.semantic.node(input).content;
        if (arguments != .struct_value_literal or arguments.struct_value_literal.assumed_fields.len != 0)
            return error.UnsupportedFiniteGraphAction;
        const fields = arguments.struct_value_literal.fields;
        const formals = function.input_bindings;
        if (fields.len != formals.len) return error.UnsupportedFiniteGraphAction;
        const proofs = self.verified orelse return error.UnsupportedFiniteGraphAction;
        const proof = proofs.get(callee) orelse return error.UnprovedFiniteCallee;

        var operations_list: std.ArrayList(slots.Slots.Transfer) = .empty;
        errdefer operations_list.deinit(self.allocator);
        for (self.semantic.value_fields.items[fields.start..][0..fields.len], self.semantic.binding_refs.items[formals.start..][0..formals.len]) |field, formal| {
            const ty = self.semantic.semanticType(self.semantic.binding(formal).ty);
            if (ty == .pointer) {
                const actual = self.semantic.node(field.value);
                const actual_type = self.semantic.semanticType(actual.ty orelse return error.UnsupportedFiniteGraphAction);
                if (actual_type != .pointer or ty.pointer.child != actual_type.pointer.child or
                    !ty.pointer.mutability.accepts(actual_type.pointer.mutability))
                    return error.UnsupportedFiniteGraphAction;
                // A mutable formal can use write authority over its referent.
                // The verified fragment has no externally visible safety-state
                // updates, so this obligation holds at call entry.
                const mode: slots.Slots.Access = if (ty.pointer.mutability == .read_write) .write else .read;
                if (actual.content == .address_of) {
                    const referent = self.semantic.node(actual.content.address_of).content;
                    if (referent != .binding_use) return error.UnsupportedFiniteGraphAction;
                    const place = try self.storageSlot(referent.binding_use);
                    try operations_list.appendSlice(self.allocator, &.{
                        .{ .require_access = .{ .slot = place.region, .mode = if (actual_type.pointer.mutability == .read_write) .write else mode } },
                        .{ .require_initialized = place.region },
                    });
                } else {
                    const reference = try self.referenceExpression(field.value);
                    try operations_list.append(self.allocator, .{ .require_reference_access = .{
                        .slot = reference.receiver,
                        .mode = mode,
                        .require_initialized_region = true,
                    } });
                }
            } else {
                const argument_read = try self.readPlainValue(field.value, self.semantic.binding(formal).ty);
                try operations_list.appendSlice(self.allocator, argument_read.operations);
                if (!argument_read.may_return)
                    return .{ .operations = try operations_list.toOwnedSlice(self.allocator), .may_return = false };
            }
        }
        return .{ .operations = try operations_list.toOwnedSlice(self.allocator), .may_return = proof.may_return };
    }

    fn leaveScope(self: Resolver, block: graph.GlobalBlockId) !Flow.ResolvedEdge {
        const nodes = scopeNodes(self.semantic, block);
        if (self.semantic.blocks.items[@intFromEnum(block)].ret_val) |result| {
            // A trailing statement already executed on the incoming edge.
            if (nodes.len == 0 or nodes[nodes.len - 1] != result)
                return error.UnsupportedFiniteGraphAction;
        }
        var sequence: std.ArrayList(slots.Slots.Transfer) = .empty;
        errdefer sequence.deinit(self.allocator);
        var index = nodes.len;
        while (index != 0) {
            index -= 1;
            const content = self.semantic.node(nodes[index]).content;
            if (content != .binding_declaration) continue;
            const storage = try self.storageSlot(content.binding_declaration);
            try sequence.append(self.allocator, .{ .end_lexical_slot = .{ .slot = storage.region, .producer = storage.producer } });
        }
        for (self.storage) |storage| {
            if (storage.pattern_scope == block)
                try sequence.append(self.allocator, .{ .end_lexical_slot = .{ .slot = storage.region, .producer = storage.producer } });
        }
        return .{ .operations = try sequence.toOwnedSlice(self.allocator) };
    }

    fn storageSlot(self: Resolver, binding: graph.GlobalBindingId) !StorageSlot {
        for (self.storage) |storage| if (storage.binding == binding) return storage;
        return error.UnresolvedFiniteGraphReference;
    }

    fn declare(self: Resolver, id: graph.GlobalBindingId) !Flow.ResolvedEdge {
        const binding = self.semantic.binding(id);
        if (binding.deferred_initialization or binding.reinitialize_cleanup != null or binding.cleanup_arguments != null)
            return error.UnsupportedFiniteGraphAction;
        const storage = try self.storageSlot(id);
        const initializer = binding.initialization orelse return error.UnsupportedFiniteGraphAction;
        const rhs = self.semantic.node(initializer).content;
        if (isPlainValue(self.semantic, binding.ty)) {
            const value = try self.readPlainValue(initializer, binding.ty);
            if (!value.may_return) return value;
            return .{ .operations = try std.mem.concat(self.allocator, slots.Slots.Transfer, &.{
                value.operations,
                &.{ .{ .produce = storage.producer }, .{ .initialize_plain = storage.region } },
            }) };
        }
        return switch (self.semantic.semanticType(binding.ty)) {
            .pointer => blk: {
                if (rhs != .address_of) return error.UnsupportedFiniteGraphAction;
                const borrow_ops = try self.borrow(try self.referenceSlot(id), rhs.address_of);
                break :blk .{ .operations = try std.mem.concat(self.allocator, slots.Slots.Transfer, &.{
                    &.{.{ .produce = storage.producer }},
                    borrow_ops.operations,
                }) };
            },
            else => error.UnsupportedFiniteGraphAction,
        };
    }

    fn referenceSlot(self: Resolver, binding: graph.GlobalBindingId) !ReferenceSlot {
        const ty = self.semantic.binding(binding).ty;
        if (self.semantic.semanticType(ty) != .pointer) return error.UnsupportedFiniteGraphAction;
        for (self.references) |reference| {
            if (reference.binding == binding) return reference;
        }
        return error.UnresolvedFiniteGraphReference;
    }

    fn referenceExpression(self: Resolver, expression: graph.GlobalNodeId) !ReferenceSlot {
        const node = self.semantic.node(expression).content;
        if (node != .binding_use) return error.UnsupportedFiniteGraphAction;
        return self.referenceSlot(node.binding_use);
    }

    fn read(self: Resolver, expression: graph.GlobalNodeId) !Flow.ResolvedEdge {
        const reference = try self.referenceExpression(expression);
        return self.operations(&.{.{ .require_reference_access = .{ .slot = reference.receiver } }});
    }

    fn readScalar(self: Resolver, expression: graph.GlobalNodeId) anyerror!Flow.ResolvedEdge {
        const node = self.semantic.node(expression);
        if (isScalarLiteral(node)) return .{};
        switch (node.content) {
            .binary_operation => |operation| return self.readOperands(operation.left, operation.right),
            .comparison => |operation| return self.readOperands(operation.left, operation.right),
            .dereference => |dereference| {
                if (!isPlainScalar(self.semantic, dereference.ty)) return error.UnsupportedFiniteGraphAction;
                const reference = try self.referenceExpression(dereference.pointer);
                return self.operations(&.{.{ .require_reference_access = .{
                    .slot = reference.receiver,
                    .require_initialized_region = true,
                } }});
            },
            .explicit_cast => |cast| {
                const operand = self.semantic.node(cast.value);
                if (!isPlainScalar(self.semantic, cast.target_type) or
                    !isPlainScalar(self.semantic, operand.ty orelse return error.UnsupportedFiniteGraphAction))
                    return error.UnsupportedFiniteGraphAction;
                return self.readScalar(cast.value);
            },
            else => {},
        }
        if (node.content == .function_call) {
            const invocation = node.content.function_call;
            const outputs = self.semantic.function(invocation.callee).output_bindings;
            if (invocation.callee_value != null or outputs.len != 1 or
                !isPlainScalar(self.semantic, self.semantic.binding(self.semantic.binding_refs.items[outputs.start]).ty))
                return error.UnsupportedFiniteGraphAction;
            return self.call(invocation.callee, invocation.input);
        }
        if (node.content == .struct_field_access and isPlainScalar(self.semantic, node.ty orelse return error.UnsupportedFiniteGraphAction)) {
            const field = node.content.struct_field_access;
            if (try self.projectedReference(field.value)) |reference| {
                return self.operations(&.{.{ .require_reference_access = .{
                    .slot = reference.receiver,
                    .require_initialized_region = true,
                } }});
            }
            if (self.semantic.node(field.value).ty) |parent| {
                if (isPlainRecord(self.semantic, parent)) return self.readRecord(field.value);
            }
            const invocation = self.semantic.node(field.value).content;
            if (invocation != .function_call or invocation.function_call.callee_value != null)
                return error.UnsupportedFiniteGraphAction;
            const direct = invocation.function_call;
            if (field.field_index >= self.semantic.function(direct.callee).output_bindings.len)
                return error.UnsupportedFiniteGraphAction;
            return self.call(direct.callee, direct.input);
        }
        if (node.content != .binding_use or !isPlainScalar(self.semantic, self.semantic.binding(node.content.binding_use).ty))
            return error.UnsupportedFiniteGraphAction;
        return self.readStorage(node.content.binding_use);
    }

    fn readStorage(self: Resolver, binding: graph.GlobalBindingId) !Flow.ResolvedEdge {
        const storage = try self.storageSlot(binding);
        return self.operations(&.{
            .{ .require_access = .{ .slot = storage.region, .mode = .read } },
            .{ .require_initialized = storage.region },
        });
    }

    /// Follow a chain of inline fields to a single reference traversal.
    /// Authority is currently checked on the whole referent.
    fn projectedReference(self: Resolver, expression: graph.GlobalNodeId) !?ReferenceSlot {
        var current = expression;
        while (true) {
            const node = self.semantic.node(current);
            switch (node.content) {
                .dereference => |dereference| return try self.referenceExpression(dereference.pointer),
                .struct_field_access => |field| {
                    const parent = self.semantic.node(field.value);
                    const parent_type = parent.ty orelse return error.UnsupportedFiniteGraphAction;
                    const fields = types.fields(self.semantic, parent_type) orelse return error.UnsupportedFiniteGraphAction;
                    if (field.field_index >= fields.len) return error.UnsupportedFiniteGraphAction;
                    current = field.value;
                },
                else => return null,
            }
        }
    }

    fn readPlainValue(self: Resolver, expression: graph.GlobalNodeId, ty: graph.GlobalTypeId) !Flow.ResolvedEdge {
        if (isPlainRecord(self.semantic, ty)) return self.readRecord(expression);
        if (isPlainChoice(self.semantic, ty)) return self.readChoice(expression);
        return self.readScalar(expression);
    }

    fn readChoice(self: Resolver, expression: graph.GlobalNodeId) anyerror!Flow.ResolvedEdge {
        const node = self.semantic.node(expression);
        if (!isPlainChoice(self.semantic, node.ty orelse return error.UnsupportedFiniteGraphAction))
            return error.UnsupportedFiniteGraphAction;
        return switch (node.content) {
            .choice_literal => |choice| blk: {
                const payload = choice.payload orelse break :blk .{};
                const value = self.semantic.node(payload);
                const ty = value.ty orelse return error.UnsupportedFiniteGraphAction;
                if (types.isBuiltin(self.semantic, ty, .Void) and value.content == .struct_value_literal and
                    value.content.struct_value_literal.fields.len == 0 and value.content.struct_value_literal.assumed_fields.len == 0)
                    break :blk .{};
                if (!isPlainValue(self.semantic, ty)) return error.UnsupportedFiniteGraphAction;
                break :blk self.readPlainValue(payload, ty);
            },
            .binding_use => |binding| self.readStorage(binding),
            .function_call => |invocation| if (invocation.callee_value == null and
                self.semantic.function(invocation.callee).output_bindings.len == 1)
                self.call(invocation.callee, invocation.input)
            else
                error.UnsupportedFiniteGraphAction,
            else => error.UnsupportedFiniteGraphAction,
        };
    }

    fn readRecord(self: Resolver, expression: graph.GlobalNodeId) anyerror!Flow.ResolvedEdge {
        const node = self.semantic.node(expression);
        if (!isPlainRecord(self.semantic, node.ty orelse return error.UnsupportedFiniteGraphAction))
            return error.UnsupportedFiniteGraphAction;
        return switch (node.content) {
            .binding_use => |binding| self.readStorage(binding),
            .function_call => |invocation| if (invocation.callee_value == null and
                self.semantic.function(invocation.callee).output_bindings.len == 1)
                self.call(invocation.callee, invocation.input)
            else
                error.UnsupportedFiniteGraphAction,
            .struct_field_access => |field| self.readRecord(field.value),
            .struct_value_literal => |record| blk: {
                if (record.assumed_fields.len != 0) return error.UnsupportedFiniteGraphAction;
                var sequence: std.ArrayList(slots.Slots.Transfer) = .empty;
                errdefer sequence.deinit(self.allocator);
                var may_return = true;
                for (self.semantic.value_fields.items[record.fields.start..][0..record.fields.len]) |field| {
                    const ty = self.semantic.node(field.value).ty orelse return error.UnsupportedFiniteGraphAction;
                    if (!isPlainValue(self.semantic, ty)) return error.UnsupportedFiniteGraphAction;
                    const effect = try self.readPlainValue(field.value, ty);
                    try sequence.appendSlice(self.allocator, effect.operations);
                    if (!effect.may_return) {
                        may_return = false;
                        break;
                    }
                }
                break :blk .{ .operations = try sequence.toOwnedSlice(self.allocator), .may_return = may_return };
            },
            else => error.UnsupportedFiniteGraphAction,
        };
    }

    fn readOperands(self: Resolver, left: graph.GlobalNodeId, right: graph.GlobalNodeId) !Flow.ResolvedEdge {
        const first = try self.readScalar(left);
        if (!first.may_return) return first;
        const second = try self.readScalar(right);
        return .{
            .operations = try std.mem.concat(self.allocator, slots.Slots.Transfer, &.{ first.operations, second.operations }),
            .may_return = second.may_return,
        };
    }

    fn assign(self: Resolver, binding: graph.GlobalBindingId, expression: graph.GlobalNodeId) !Flow.ResolvedEdge {
        const destination = self.semantic.binding(binding);
        if (!isPlainValue(self.semantic, destination.ty)) return self.copy(binding, expression);
        if (destination.mutability == .constant) return error.UnsupportedFiniteGraphAction;
        const storage = try self.storageSlot(binding);
        const rhs = try self.readPlainValue(expression, destination.ty);
        if (!rhs.may_return) return rhs;
        const write = [_]slots.Slots.Transfer{
            .{ .require_access = .{ .slot = storage.region, .mode = .write } },
            .{ .initialize_plain = storage.region },
        };
        if (self.tracked_output) |output| {
            if (output.binding == binding) {
                const sequence = try self.allocator.alloc(slots.Slots.Transfer, rhs.operations.len + write.len + output.variants.len);
                @memcpy(sequence[0..rhs.operations.len], rhs.operations);
                @memcpy(sequence[rhs.operations.len..][0..write.len], &write);
                for (sequence[rhs.operations.len + write.len ..], 0..) |*effect, index| {
                    const mask = self.choicePossibilities(expression, @enumFromInt(output.variants.start + index));
                    effect.* = switch (mask) {
                        1, 2 => .{ .set_choice = .{ .test_index = index, .matches = mask == 1 } },
                        else => .{ .forget_choice = index },
                    };
                }
                return .{ .operations = sequence };
            }
        }
        return .{ .operations = try std.mem.concat(self.allocator, slots.Slots.Transfer, &.{ rhs.operations, &write }) };
    }

    fn copy(self: Resolver, binding: graph.GlobalBindingId, expression: graph.GlobalNodeId) !Flow.ResolvedEdge {
        if (self.semantic.binding(binding).mutability == .constant) return error.UnsupportedFiniteGraphAction;
        const destination = try self.referenceSlot(binding);
        const rhs = self.semantic.node(expression).content;
        if (rhs == .address_of) return self.borrow(destination, rhs.address_of);
        const source = try self.referenceExpression(expression);
        return self.operations(&.{
            .{ .require_access = .{ .slot = source.receiver, .mode = .read } },
            .{ .require_initialized = source.receiver },
            .{ .require_access = .{ .slot = destination.receiver, .mode = .write } },
            .{ .copy_reference = .{ .destination = destination.receiver, .source = source.receiver, .definite = true } },
        });
    }

    fn borrow(self: Resolver, destination: ReferenceSlot, child: graph.GlobalNodeId) !Flow.ResolvedEdge {
        const node = self.semantic.node(child).content;
        if (node != .binding_use) return error.UnsupportedFiniteGraphAction;
        const binding = self.semantic.binding(node.binding_use);
        const pointer = self.semantic.semanticType(self.semantic.binding(destination.binding).ty).pointer;
        if (binding.ty != pointer.child or (pointer.mutability == .read_write and binding.mutability == .constant))
            return error.UnsupportedFiniteGraphAction;
        for (self.storage) |storage| {
            if (storage.binding != node.binding_use) continue;
            return self.operations(&.{
                .{ .require_access = .{ .slot = storage.region, .mode = if (pointer.mutability == .read_write) .write else .read } },
                .{ .require_initialized = storage.region },
                .{ .require_access = .{ .slot = destination.receiver, .mode = .write } },
                .{ .observe = .{ .slot = destination.receiver, .producer = storage.producer, .region = storage.region } },
            });
        }
        return error.UnresolvedFiniteGraphReference;
    }

    fn store(self: Resolver, address_node: graph.GlobalNodeId, value_node: graph.GlobalNodeId, has_cleanup_target: bool) !Flow.ResolvedEdge {
        const node = self.semantic.node(address_node);
        if (node.content == .address_of) {
            const address_type = self.semantic.semanticType(node.ty orelse return error.UnsupportedFiniteGraphAction);
            if (address_type != .pointer or address_type.pointer.mutability != .read_write or
                !isPlainScalar(self.semantic, address_type.pointer.child))
                return error.UnsupportedFiniteGraphAction;
            const target = node.content.address_of;
            if (self.semantic.node(target).content != .struct_field_access) return error.UnsupportedFiniteGraphAction;
            const reference = (try self.projectedReference(target)) orelse return error.UnsupportedFiniteGraphAction;
            const base_type = self.semantic.semanticType(self.semantic.binding(reference.binding).ty).pointer;
            if (base_type.mutability != .read_write) return error.UnsupportedFiniteGraphAction;
            return self.storeScalar(reference.receiver, value_node);
        }
        const address = try self.referenceExpression(address_node);
        const address_type = self.semantic.semanticType(self.semantic.binding(address.binding).ty).pointer;
        if (address_type.mutability != .read_write) return error.UnsupportedFiniteGraphAction;
        if (isPlainScalar(self.semantic, address_type.child)) return self.storeScalar(address.receiver, value_node);
        if (has_cleanup_target) return error.UnsupportedFiniteGraphAction;
        const source = try self.referenceExpression(value_node);
        if (address_type.child != self.semantic.binding(source.binding).ty)
            return error.UnsupportedFiniteGraphAction;
        return self.operations(&.{.{ .store_reference = .{ .address = address.receiver, .source = source.receiver } }});
    }

    fn storeField(self: Resolver, pointer: graph.GlobalNodeId, field_index: u32, value: graph.GlobalNodeId) !Flow.ResolvedEdge {
        const address = try self.referenceExpression(pointer);
        const pointer_type = self.semantic.semanticType(self.semantic.binding(address.binding).ty).pointer;
        if (pointer_type.mutability != .read_write) return error.UnsupportedFiniteGraphAction;
        const fields = types.fields(self.semantic, pointer_type.child) orelse return error.UnsupportedFiniteGraphAction;
        if (field_index >= fields.len or !isPlainScalar(self.semantic, self.semantic.fields.items[fields.start + field_index].ty))
            return error.UnsupportedFiniteGraphAction;
        return self.storeScalar(address.receiver, value);
    }

    fn storeScalar(self: Resolver, receiver: usize, expression: graph.GlobalNodeId) !Flow.ResolvedEdge {
        const rhs = try self.readScalar(expression);
        if (!rhs.may_return) return rhs;
        // An initialized scalar overwrite preserves all tracked safety facts.
        // The whole-region check conservatively includes inline fields.
        return .{ .operations = try std.mem.concat(self.allocator, slots.Slots.Transfer, &.{
            rhs.operations,
            &.{.{ .require_reference_access = .{ .slot = receiver, .mode = .write } }},
        }) };
    }

    fn operations(self: Resolver, sequence: []const slots.Slots.Transfer) !Flow.ResolvedEdge {
        return .{ .operations = try self.allocator.dupe(slots.Slots.Transfer, sequence) };
    }
};

test "safety finite graph validates reference copies and subsequent reads in order" {
    const a = std.testing.allocator;
    var semantic: graph.GlobalSemanticGraph = .{};
    defer semantic.deinit(a);
    const source: @FieldType(graph.Node, "source") = .{ .file_index = 0, .offset = 0 };
    const boolean: graph.GlobalTypeId = @enumFromInt(0);
    const pointer: graph.GlobalTypeId = @enumFromInt(1);
    const binding: graph.GlobalBindingId = @enumFromInt(0);
    try semantic.types.appendSlice(a, &.{ .{ .builtin = .Bool }, .{ .pointer = .{ .child = boolean, .mutability = .read_write } } });
    try semantic.bindings.append(a, .{ .name = .{ .start = 0, .len = 0 }, .source = source, .ty = pointer, .mutability = .constant });
    try semantic.nodes.appendSlice(a, &.{
        .{ .source = source, .ty = pointer, .content = .{ .binding_use = binding } },
        .{ .source = source, .ty = boolean, .content = .{ .dereference = .{ .pointer = @enumFromInt(0), .ty = boolean, .pointer_type = pointer } } },
    });
    try semantic.node_refs.append(a, @enumFromInt(1));
    try semantic.blocks.append(a, .{ .nodes = .{ .start = 0, .len = 1 } });
    const flow = try Flow.lower(a, &semantic, @enumFromInt(0));
    defer flow.deinit(a);

    for ([_]enum { current, historical, loaned }{ .current, .historical, .loaned }) |entry| {
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const initial = try slots.Slots.initEntry(a, .{ .slots = 2, .producers = 1, .receipt_sites = 1, .reference_regions = &.{1} });
        try initial.observeReference(0, 0, 1);
        if (entry == .historical) initial.age(0);
        if (entry == .loaned) initial.suspendAccess(1, 0, true);
        const headers = try a.alloc(?slots.Slots, flow.blocks.len);
        defer a.free(headers);
        @memset(headers, null);
        defer for (headers) |header| if (header) |state| state.deinit(a);
        const resolver: Resolver = .{
            .semantic = &semantic,
            .allocator = arena.allocator(),
            .references = &.{.{ .binding = binding, .receiver = 0 }},
        };
        var failure: ?slots.Program.Failure = null;
        const result = flow.solveSlots(a, headers, initial, resolver, &failure, .{});
        if (entry == .current) {
            try result;
            try std.testing.expect(headers[flow.normal_exit] != null);
        } else {
            try std.testing.expectError(error.UnprovedObservation, result);
            try std.testing.expectEqual(flow.entry, failure.?.block);
        }
    }

    // A new referent replaces the destination snapshot. The sibling
    // retains the observation of its original region.
    const destination: graph.GlobalBindingId = @enumFromInt(1);
    try semantic.bindings.append(a, .{ .name = .{ .start = 0, .len = 0 }, .source = source, .ty = pointer, .mutability = .variable });
    try semantic.nodes.appendSlice(a, &.{
        .{ .source = source, .ty = null, .content = .{ .assignment = .{ .binding = destination, .value = @enumFromInt(0) } } },
        .{ .source = source, .ty = pointer, .content = .{ .binding_use = destination } },
        .{ .source = source, .ty = boolean, .content = .{ .dereference = .{ .pointer = @enumFromInt(3), .ty = boolean, .pointer_type = pointer } } },
    });
    try semantic.node_refs.appendSlice(a, &.{ @enumFromInt(2), @enumFromInt(4) });
    try semantic.blocks.append(a, .{ .nodes = .{ .start = 1, .len = 2 } });
    const copied_flow = try Flow.lower(a, &semantic, @enumFromInt(1));
    defer copied_flow.deinit(a);
    try semantic.blocks.append(a, .{ .nodes = .{ .start = 1, .len = 1 } });
    const assignment_flow = try Flow.lower(a, &semantic, @enumFromInt(2));
    defer assignment_flow.deinit(a);

    for ([_]enum { current, historical, uninitialized, loaned_destination }{ .current, .historical, .uninitialized, .loaned_destination }) |entry| {
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const initial = try slots.Slots.initEntry(a, .{ .slots = 5, .producers = 1, .receipt_sites = 1, .reference_regions = &.{ 2, 4 } });
        try initial.observeReference(1, 0, 4);
        try initial.observeReference(3, 0, 4);
        initial.age(0);
        if (entry != .uninitialized) try initial.observeReference(0, 0, 2);
        if (entry == .historical) initial.age(0);
        if (entry == .loaned_destination) initial.suspendAccess(1, 0, true);
        if (entry == .current) initial.suspendAccess(4, 0, true);
        const selected_flow = if (entry == .uninitialized or entry == .loaned_destination) assignment_flow else copied_flow;
        const headers = try a.alloc(?slots.Slots, selected_flow.blocks.len);
        defer a.free(headers);
        @memset(headers, null);
        defer for (headers) |header| if (header) |state| state.deinit(a);
        const resolver: Resolver = .{
            .semantic = &semantic,
            .allocator = arena.allocator(),
            .references = &.{
                .{ .binding = binding, .receiver = 0 },
                .{ .binding = destination, .receiver = 1 },
            },
        };
        var failure: ?slots.Program.Failure = null;
        const result = selected_flow.solveSlots(a, headers, initial, resolver, &failure, .{});
        switch (entry) {
            .current => {
                try result;
                const state = headers[copied_flow.normal_exit].?;
                try std.testing.expect(state.observation(1, 0).provesCurrent());
                try std.testing.expect(state.observation(3, 0).historical);
            },
            .historical => {
                try std.testing.expectError(error.UnprovedObservation, result);
                try std.testing.expect(failure.?.block != selected_flow.entry);
            },
            .uninitialized => {
                try std.testing.expectError(error.UnprovedObservation, result);
                try std.testing.expectEqual(selected_flow.entry, failure.?.block);
            },
            .loaned_destination => {
                try std.testing.expectError(error.UnprovedAuthority, result);
                try std.testing.expectEqual(selected_flow.entry, failure.?.block);
            },
        }
    }

    const pointer_to_pointer: graph.GlobalTypeId = @enumFromInt(2);
    const address_binding: graph.GlobalBindingId = @enumFromInt(2);
    try semantic.types.append(a, .{ .pointer = .{ .child = pointer, .mutability = .read_write } });
    try semantic.bindings.append(a, .{ .name = .{ .start = 0, .len = 0 }, .source = source, .ty = pointer_to_pointer, .mutability = .constant });
    try semantic.nodes.appendSlice(a, &.{
        .{ .source = source, .ty = pointer_to_pointer, .content = .{ .binding_use = address_binding } },
        .{ .source = source, .ty = null, .content = .{ .pointer_assignment = .{ .pointer = @enumFromInt(5), .value = @enumFromInt(0) } } },
    });
    try semantic.node_refs.appendSlice(a, &.{ @enumFromInt(6), @enumFromInt(4) });
    try semantic.blocks.append(a, .{ .nodes = .{ .start = 3, .len = 2 } });
    const store_flow = try Flow.lower(a, &semantic, @enumFromInt(3));
    defer store_flow.deinit(a);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const initial = try slots.Slots.initEntry(a, .{ .slots = 5, .producers = 2, .receipt_sites = 1, .reference_regions = &.{ 1, 2, 4 } });
    try initial.observeReference(1, 0, 4);
    initial.age(0);
    try initial.observeReference(0, 0, 2);
    try initial.observeReference(3, 1, 1);
    initial.suspendAccess(4, 0, true);
    const headers = try a.alloc(?slots.Slots, store_flow.blocks.len);
    defer a.free(headers);
    @memset(headers, null);
    defer for (headers) |header| if (header) |state| state.deinit(a);
    try store_flow.solveSlots(a, headers, initial, Resolver{
        .semantic = &semantic,
        .allocator = arena.allocator(),
        .references = &.{
            .{ .binding = binding, .receiver = 0 },
            .{ .binding = destination, .receiver = 1 },
            .{ .binding = address_binding, .receiver = 3 },
        },
    }, null, .{});
    try std.testing.expect(headers[store_flow.normal_exit].?.observation(1, 0).provesCurrent());
}

test "safety graph constructs a current reference from an initialized lexical region" {
    const a = std.testing.allocator;
    var semantic: graph.GlobalSemanticGraph = .{};
    defer semantic.deinit(a);
    const source: @FieldType(graph.Node, "source") = .{ .file_index = 0, .offset = 0 };
    const boolean: graph.GlobalTypeId = @enumFromInt(0);
    const pointer: graph.GlobalTypeId = @enumFromInt(1);
    const referent: graph.GlobalBindingId = @enumFromInt(0);
    const destination: graph.GlobalBindingId = @enumFromInt(1);
    try semantic.types.appendSlice(a, &.{ .{ .builtin = .Bool }, .{ .pointer = .{ .child = boolean, .mutability = .read_write } } });
    for ([_]graph.GlobalTypeId{ boolean, pointer }) |ty| {
        try semantic.bindings.append(a, .{ .name = .{ .start = 0, .len = 0 }, .source = source, .ty = ty, .mutability = .variable });
    }
    try semantic.nodes.appendSlice(a, &.{
        .{ .source = source, .ty = boolean, .content = .{ .binding_use = referent } },
        .{ .source = source, .ty = pointer, .content = .{ .address_of = @enumFromInt(0) } },
        .{ .source = source, .ty = null, .content = .{ .assignment = .{ .binding = destination, .value = @enumFromInt(1) } } },
    });
    try semantic.node_refs.append(a, @enumFromInt(2));
    try semantic.blocks.append(a, .{ .nodes = .{ .start = 0, .len = 1 } });
    const flow = try Flow.lower(a, &semantic, @enumFromInt(0));
    defer flow.deinit(a);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const resolver: Resolver = .{
        .semantic = &semantic,
        .allocator = arena.allocator(),
        .references = &.{.{ .binding = destination, .receiver = 0 }},
        .storage = &.{.{ .binding = referent, .region = 1, .producer = 0 }},
    };
    for ([_]enum { initialized, uninitialized, shared_loan }{ .initialized, .uninitialized, .shared_loan }) |entry| {
        const initial = try slots.Slots.initEntry(a, .{ .slots = 3, .producers = 1, .receipt_sites = 1, .reference_regions = &.{1} });
        try initial.observeReference(2, 0, 1);
        initial.age(0);
        if (entry != .uninitialized) initial.initialization[1] = .{ .initialized = true };
        if (entry == .shared_loan) initial.suspendAccess(1, 0, false);
        const headers = try a.alloc(?slots.Slots, flow.blocks.len);
        defer a.free(headers);
        @memset(headers, null);
        defer for (headers) |header| if (header) |state| state.deinit(a);
        const result = flow.solveSlots(a, headers, initial, resolver, null, .{});
        switch (entry) {
            .initialized => {
                try result;
                const exit = headers[flow.normal_exit].?;
                const read: slots.Slots.Transfer = .{ .require_reference_access = .{ .slot = 0 } };
                try read.apply(exit, a);
                try std.testing.expect(exit.observation(2, 0).historical);
            },
            .uninitialized => try std.testing.expectError(error.UnprovedObservation, result),
            .shared_loan => try std.testing.expectError(error.UnprovedAuthority, result),
        }
    }
}

test "safety lexical graph frame retires a borrowed local on scope exit" {
    const a = std.testing.allocator;
    var semantic: graph.GlobalSemanticGraph = .{};
    defer semantic.deinit(a);
    const source: @FieldType(graph.Node, "source") = .{ .file_index = 0, .offset = 0 };
    const boolean: graph.GlobalTypeId = @enumFromInt(0);
    const pointer: graph.GlobalTypeId = @enumFromInt(1);
    const outer: graph.GlobalBindingId = @enumFromInt(0);
    const inner: graph.GlobalBindingId = @enumFromInt(1);
    const reference: graph.GlobalBindingId = @enumFromInt(2);
    try semantic.types.appendSlice(a, &.{ .{ .builtin = .Bool }, .{ .pointer = .{ .child = boolean, .mutability = .read_write } } });
    for ([_]graph.GlobalTypeId{ boolean, boolean, pointer }, [_]graph.GlobalNodeId{ @enumFromInt(0), @enumFromInt(0), @enumFromInt(3) }) |ty, initializer| {
        try semantic.bindings.append(a, .{ .name = .{ .start = 0, .len = 0 }, .source = source, .ty = ty, .mutability = .variable, .initialization = initializer });
    }
    try semantic.nodes.appendSlice(a, &.{
        .{ .source = source, .ty = boolean, .content = .{ .bool_literal = true } },
        .{ .source = source, .ty = boolean, .content = .{ .binding_use = outer } },
        .{ .source = source, .ty = boolean, .content = .{ .binding_use = inner } },
        .{ .source = source, .ty = pointer, .content = .{ .address_of = @enumFromInt(1) } },
        .{ .source = source, .ty = pointer, .content = .{ .address_of = @enumFromInt(2) } },
        .{ .source = source, .ty = null, .content = .{ .binding_declaration = outer } },
        .{ .source = source, .ty = null, .content = .{ .binding_declaration = inner } },
        .{ .source = source, .ty = null, .content = .{ .binding_declaration = reference } },
        .{ .source = source, .ty = null, .content = .{ .assignment = .{ .binding = reference, .value = @enumFromInt(4) } } },
        .{ .source = source, .ty = null, .content = .{ .code_block = @enumFromInt(0) } },
        .{ .source = source, .ty = pointer, .content = .{ .binding_use = reference } },
        .{ .source = source, .ty = boolean, .content = .{ .dereference = .{ .pointer = @enumFromInt(10), .ty = boolean, .pointer_type = pointer } } },
    });
    for ([_]u32{ 6, 8, 11, 5, 7, 9, 11 }) |id| try semantic.node_refs.append(a, @enumFromInt(id));
    try semantic.blocks.appendSlice(a, &.{
        .{ .nodes = .{ .start = 0, .len = 3 }, .ret_val = @enumFromInt(11) },
        .{ .nodes = .{ .start = 3, .len = 3 } },
    });
    for ([_]bool{ false, true }) |read_after_scope| {
        semantic.blocks.items[1].nodes.len = if (read_after_scope) 4 else 3;
        semantic.blocks.items[1].ret_val = @enumFromInt(if (read_after_scope) @as(u32, 11) else 9);
        const flow = try Flow.lower(a, &semantic, @enumFromInt(1));
        defer flow.deinit(a);
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const frame = try LexicalFrame.build(arena.allocator(), &semantic, flow);
        try std.testing.expectEqual(@as(usize, 3), frame.layout.slots);
        const initial = try slots.Slots.initEntry(a, frame.layout);
        const headers = try a.alloc(?slots.Slots, flow.blocks.len);
        defer a.free(headers);
        @memset(headers, null);
        defer for (headers) |header| if (header) |state| state.deinit(a);
        const result = flow.solveSlots(a, headers, initial, frame.resolver, null, .{});
        if (read_after_scope) {
            try std.testing.expectError(error.UnprovedObservation, result);
        } else {
            try result;
            try std.testing.expect(headers[flow.normal_exit] != null);
        }
    }
}

test "safety finite function frames require initialized outputs on every returning path" {
    const a = std.testing.allocator;
    var semantic: graph.GlobalSemanticGraph = .{};
    defer semantic.deinit(a);
    const source: @FieldType(graph.Node, "source") = .{ .file_index = 0, .offset = 0 };
    const boolean: graph.GlobalTypeId = @enumFromInt(0);
    const input: graph.GlobalBindingId = @enumFromInt(0);
    const output: graph.GlobalBindingId = @enumFromInt(1);
    try semantic.types.append(a, .{ .builtin = .Bool });
    for ([_]bool{ false, true }) |mutable| {
        try semantic.bindings.append(a, .{ .name = .{ .start = 0, .len = 0 }, .source = source, .ty = boolean, .mutability = if (mutable) .variable else .constant });
    }
    try semantic.binding_refs.appendSlice(a, &.{ input, output });
    try semantic.nodes.appendSlice(a, &.{
        .{ .source = source, .ty = boolean, .content = .{ .binding_use = input } },
        .{ .source = source, .ty = boolean, .content = .{ .bool_literal = true } },
        .{ .source = source, .ty = null, .content = .{ .assignment = .{ .binding = output, .value = @enumFromInt(1) } } },
        .{ .source = source, .ty = null, .content = .{ .if_statement = .{ .condition = @enumFromInt(0), .then_block = @enumFromInt(0), .else_block = null } } },
    });
    try semantic.node_refs.appendSlice(a, &.{ @enumFromInt(2), @enumFromInt(3) });
    try semantic.blocks.appendSlice(a, &.{
        .{ .nodes = .{ .start = 0, .len = 1 } },
        .{ .nodes = .{ .start = 1, .len = 1 } },
    });
    const function: graph.Function = .{
        .declaration = @enumFromInt(0),
        .input = .{ .start = 0, .len = 1 },
        .output = .{ .start = 1, .len = 1 },
        .input_bindings = .{ .start = 0, .len = 1 },
        .output_bindings = .{ .start = 1, .len = 1 },
    };
    const flow = try Flow.lower(a, &semantic, @enumFromInt(1));
    defer flow.deinit(a);
    for ([_]bool{ false, true }) |defaulted| {
        semantic.bindings.items[1].initialization = if (defaulted) @enumFromInt(1) else null;
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const frame = try LexicalFrame.buildFunction(arena.allocator(), &semantic, flow, function, null);
        const headers = try a.alloc(?slots.Slots, flow.blocks.len);
        defer a.free(headers);
        @memset(headers, null);
        defer for (headers) |header| if (header) |state| state.deinit(a);
        try flow.solveSlots(a, headers, try frame.entry(a), frame.resolver, null, .{});
        if (defaulted) {
            try frame.checkOutputs(flow, headers);
        } else {
            try std.testing.expectError(error.UnprovedObservation, frame.checkOutputs(flow, headers));
        }
    }
}

test "safety symbolic reference parameters do not prove separate authority" {
    const a = std.testing.allocator;
    var semantic: graph.GlobalSemanticGraph = .{};
    defer semantic.deinit(a);
    const source: @FieldType(graph.Node, "source") = .{ .file_index = 0, .offset = 0 };
    const boolean: graph.GlobalTypeId = @enumFromInt(0);
    const pointer: graph.GlobalTypeId = @enumFromInt(1);
    const first: graph.GlobalBindingId = @enumFromInt(0);
    const second: graph.GlobalBindingId = @enumFromInt(1);
    try semantic.types.appendSlice(a, &.{ .{ .builtin = .Bool }, .{ .pointer = .{ .child = boolean, .mutability = .read_write } } });
    for (0..2) |_| try semantic.bindings.append(a, .{ .name = .{ .start = 0, .len = 0 }, .source = source, .ty = pointer, .mutability = .constant });
    try semantic.binding_refs.appendSlice(a, &.{ first, second });
    try semantic.nodes.appendSlice(a, &.{
        .{ .source = source, .ty = pointer, .content = .{ .binding_use = first } },
        .{ .source = source, .ty = boolean, .content = .{ .bool_literal = true } },
        .{ .source = source, .ty = null, .content = .{ .pointer_assignment = .{ .pointer = @enumFromInt(0), .value = @enumFromInt(1) } } },
    });
    try semantic.node_refs.append(a, @enumFromInt(2));
    try semantic.blocks.append(a, .{ .nodes = .{ .start = 0, .len = 1 } });
    const flow = try Flow.lower(a, &semantic, @enumFromInt(0));
    defer flow.deinit(a);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var frame = try LexicalFrame.buildFunction(arena.allocator(), &semantic, flow, .{
        .declaration = @enumFromInt(0),
        .input = .{ .start = 0, .len = 2 },
        .output = .{ .start = 0, .len = 0 },
        .input_bindings = .{ .start = 0, .len = 2 },
    }, null);
    frame.layout.receipt_sites = 1;
    try std.testing.expectEqual(@as(usize, 2), frame.external.len);
    for ([_]bool{ false, true }) |loaned| {
        const headers = try a.alloc(?slots.Slots, flow.blocks.len);
        defer a.free(headers);
        @memset(headers, null);
        defer for (headers) |header| if (header) |state| state.deinit(a);
        const initial = try frame.entry(a);
        if (loaned) initial.suspendAccess(frame.external[1].region, 0, false);
        const result = flow.solveSlots(a, headers, initial, frame.resolver, null, .{});
        if (loaned) {
            try std.testing.expectError(error.UnprovedObservation, result);
        } else try result;
    }
}

test "safety finite calls distinguish borrowing from forwarding a reference" {
    const a = std.testing.allocator;
    var semantic: graph.GlobalSemanticGraph = .{};
    defer semantic.deinit(a);
    const source: @FieldType(graph.Node, "source") = .{ .file_index = 0, .offset = 0 };
    const boolean: graph.GlobalTypeId = @enumFromInt(0);
    const mutable: graph.GlobalTypeId = @enumFromInt(1);
    const shared: graph.GlobalTypeId = @enumFromInt(2);
    try semantic.types.appendSlice(a, &.{
        .{ .builtin = .Bool },
        .{ .pointer = .{ .child = boolean, .mutability = .read_write } },
        .{ .pointer = .{ .child = boolean, .mutability = .read_only } },
    });
    for ([_]graph.GlobalTypeId{ boolean, mutable, shared }) |ty|
        try semantic.bindings.append(a, .{ .name = .{ .start = 0, .len = 0 }, .source = source, .ty = ty, .mutability = .variable });
    try semantic.binding_refs.append(a, @enumFromInt(2));
    try semantic.functions.append(a, .{
        .declaration = @enumFromInt(0),
        .input = .{ .start = 0, .len = 1 },
        .output = .{ .start = 0, .len = 0 },
        .body = @enumFromInt(0),
        .input_bindings = .{ .start = 0, .len = 1 },
    });
    try semantic.nodes.appendSlice(a, &.{
        .{ .source = source, .ty = boolean, .content = .{ .binding_use = @enumFromInt(0) } },
        .{ .source = source, .ty = mutable, .content = .{ .binding_use = @enumFromInt(1) } },
        .{ .source = source, .ty = mutable, .content = .{ .address_of = @enumFromInt(0) } },
        .{ .source = source, .ty = null, .content = .{ .struct_value_literal = .{ .fields = .{ .start = 0, .len = 1 } } } },
    });
    try semantic.value_fields.append(a, .{ .name = .{ .start = 0, .len = 0 }, .value = @enumFromInt(1) });

    var proofs: VerifiedCalls = .empty;
    defer proofs.deinit(a);
    try proofs.put(a, @enumFromInt(0), .{ .may_return = false });
    const resolver: Resolver = .{
        .semantic = &semantic,
        .allocator = a,
        .references = &.{.{ .binding = @enumFromInt(1), .receiver = 0 }},
        .storage = &.{.{ .binding = @enumFromInt(0), .region = 1, .producer = 0 }},
        .verified = &proofs,
    };
    const state = try slots.Slots.initEntry(a, .{ .slots = 2, .producers = 1, .receipt_sites = 1, .reference_regions = &.{1} });
    defer state.deinit(a);
    try state.observeReference(0, 0, 1);
    state.initialization[1] = .{ .initialized = true };
    state.suspendAccess(1, 0, false);

    const forwarded = try resolver.call(@enumFromInt(0), @enumFromInt(3));
    defer a.free(forwarded.operations);
    try std.testing.expect(!forwarded.may_return);
    for (forwarded.operations) |op| try op.apply(state, a);

    semantic.value_fields.items[0].value = @enumFromInt(2);
    const borrowed = try resolver.call(@enumFromInt(0), @enumFromInt(3));
    defer a.free(borrowed.operations);
    try std.testing.expectError(error.UnprovedAuthority, borrowed.operations[0].apply(state, a));
}

test "safety structural scalar record projections read the copied input slot" {
    const a = std.testing.allocator;
    var semantic: graph.GlobalSemanticGraph = .{};
    defer semantic.deinit(a);
    const source: @FieldType(graph.Node, "source") = .{ .file_index = 0, .offset = 0 };
    const number: graph.GlobalTypeId = @enumFromInt(0);
    const record: graph.GlobalTypeId = @enumFromInt(1);
    const binding: graph.GlobalBindingId = @enumFromInt(0);
    try semantic.types.appendSlice(a, &.{
        .{ .builtin = .UIntNative },
        .{ .structural = .{ .fields = .{ .start = 0, .len = 1 } } },
    });
    try semantic.fields.append(a, .{ .name = .{ .start = 0, .len = 0 }, .source = source, .ty = number });
    try semantic.bindings.append(a, .{ .name = .{ .start = 0, .len = 0 }, .source = source, .ty = record, .mutability = .constant });
    try semantic.nodes.appendSlice(a, &.{
        .{ .source = source, .ty = record, .content = .{ .binding_use = binding } },
        .{ .source = source, .ty = number, .content = .{ .struct_field_access = .{
            .value = @enumFromInt(0),
            .field_name = .{ .start = 0, .len = 0 },
            .field_index = 0,
        } } },
    });
    const resolver: Resolver = .{
        .semantic = &semantic,
        .allocator = a,
        .references = &.{},
        .storage = &.{.{ .binding = binding, .region = 0, .producer = 0 }},
    };
    const effect = try resolver.readScalar(@enumFromInt(1));
    defer a.free(effect.operations);
    const state = try slots.Slots.initEntry(a, .{ .slots = 1, .producers = 1 });
    defer state.deinit(a);
    try std.testing.expectError(error.UnprovedObservation, effect.operations[1].apply(state, a));
    state.initialization[0] = .{ .initialized = true };
    for (effect.operations) |operation| try operation.apply(state, a);
}

test "safety finite match prunes only the infeasible edge of a known choice" {
    const a = std.testing.allocator;
    var semantic: graph.GlobalSemanticGraph = .{};
    defer semantic.deinit(a);
    const source: @FieldType(graph.Node, "source") = .{ .file_index = 0, .offset = 0 };
    const choice: graph.GlobalTypeId = @enumFromInt(0);
    try semantic.types.append(a, .{ .structural_choice = .{ .variants = .{ .start = 0, .len = 2 } } });
    try semantic.nodes.append(a, .{ .source = source, .ty = choice, .content = .{ .choice_literal = .{
        .choice_type = choice,
        .variant = @enumFromInt(1),
        .payload = null,
    } } });
    try semantic.switches.append(a, .{
        .expression = @enumFromInt(0),
        .cases = .{ .start = 0, .len = 1 },
        .default_block = null,
    });
    try semantic.switch_cases.append(a, .{
        .value = @enumFromInt(0),
        .variant = @enumFromInt(0),
        .body = @enumFromInt(0),
    });
    const resolver: Resolver = .{ .semantic = &semantic, .allocator = a, .references = &.{} };
    const action: Flow.Block.Action = .{ .switch_case = .{ .selection = @enumFromInt(0), .case = @enumFromInt(0) } };
    try std.testing.expect(!(try resolver.resolve(0, action, .{ .destination = 1, .outcome = .matched })).may_return);
    try std.testing.expect((try resolver.resolve(0, action, .{ .destination = 2, .outcome = .unmatched })).may_return);
    semantic.switch_cases.items[0].variant = @enumFromInt(1);
    try std.testing.expect((try resolver.resolve(0, action, .{ .destination = 1, .outcome = .matched })).may_return);
    try std.testing.expect(!(try resolver.resolve(0, action, .{ .destination = 2, .outcome = .unmatched })).may_return);
}
