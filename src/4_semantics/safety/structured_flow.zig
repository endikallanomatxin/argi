//! Execution edges for safety effects. Evaluation, cleanup, propagation
//! and exit order are explicit before any function effects are published.
const std = @import("std");
const primitives = @import("../primitives/schema.zig");
const types = @import("../global/types.zig");
const graph = @import("../global/graph.zig");
const dataflow = @import("finite_dataflow.zig");
const SemanticLoop = dataflow.SemanticLoop;

pub const CallProjection = struct { site: graph.GlobalNodeId, index: u32 = 0 };

// Sema has already unpacked a single output, including an explicit use of
// its label. A field of that value is a real projection. Only a multi-output
// call still has an outer result record from which to select an ordinal.
pub fn callProjection(sem: *const graph.GlobalSemanticGraph, site: graph.GlobalNodeId) CallProjection {
    const outer = sem.node(site).content;
    const candidate = if (outer == .move_value) outer.move_value else site;
    const node = sem.node(candidate).content;
    if (node == .struct_field_access) {
        const field = node.struct_field_access;
        const base = sem.node(field.value).content;
        if (base == .function_call and sem.function(base.function_call.callee).output.len > 1)
            return .{ .site = field.value, .index = field.field_index };
        if (base == .virtual_call) {
            const call = sem.virtual_calls.items[@intFromEnum(base.virtual_call)];
            if (types.fields(sem, call.output_type)) |outputs|
                if (outputs.len > 1) return .{ .site = field.value, .index = field.field_index };
        }
    }
    return .{ .site = if (node == .function_call or node == .virtual_call) candidate else site };
}

pub const Flow = struct {
    pub const Block = struct {
        const DestinationPhase = enum { capture, validate };
        pub const Action = union(enum) {
            none,
            statement: graph.GlobalNodeId,
            // A value that must survive another evaluation before its use.
            // The same semantic node can occur in different expressions or
            // on both sides of a branch. Each use has its own continuation.
            produce: struct { expression: graph.GlobalNodeId, consumer: usize },
            // A direct assignment can initialize a constant once. Place
            // the obligation on the normal edge of the complete write,
            // including when a call supplies the value.
            initialize_once: graph.GlobalNodeId,
            // Evaluate the destination once, before preparing the RHS. The
            // write site identifies the same selection at cleanup and commit.
            destination: struct { write: graph.GlobalNodeId, phase: DestinationPhase },
            leave_scope: graph.GlobalBlockId,
            condition: struct {
                expression: graph.GlobalNodeId,
                statement: graph.GlobalNodeId,
                choice_test: ?primitives.ChoiceTagTest(graph.Ids) = null,
            },
            choice_value: graph.GlobalNodeId,
            // Both a match arm and a fallible binding select one subtree
            // of an already evaluated value. Only the failure edge of !
            // additionally constructs a result before returning.
            select_variant: struct {
                expression: graph.GlobalNodeId,
                variant: graph.GlobalVariantId,
                payload_binding: ?graph.GlobalBindingId,
                payload_mode: primitives.MatchCaseMode,
                payload_field: ?u32 = null,
                propagate: ?graph.GlobalErrorPropagationId = null,
            },
        };
        action: Action,
        cleanup: union(enum) { whole, field: u32, variant: u32, finish, captured: graph.GlobalNodeId } = .whole,
        // The destination stays at the original statement. Only the
        // expression evaluated at this point changes.
        operand: union(enum) { original, replacement: graph.GlobalNodeId, result: graph.GlobalNodeId } = .original,
        // Tests have matching and nonmatching destinations in that order.
        successors: [2]?usize,

        pub const BindingWrite = struct { binding: graph.GlobalBindingId, value: graph.GlobalNodeId };

        /// A checked pointer write can select an entire lexical place. The
        /// global replacement verifier has already matched its cleanup target
        /// with the destination used by both backends.
        pub fn selectedBinding(semantic: *const graph.GlobalSemanticGraph, write: graph.GlobalNodeId) ?graph.GlobalBindingId {
            const node = semantic.node(write).content;
            if (node != .pointer_assignment) return null;
            const target = semantic.node(node.pointer_assignment.cleanup_target orelse return null).content;
            if (target != .binding_use) return null;
            const ty = semantic.binding(target.binding_use).ty;
            return if (@import("value_shape.zig").transport(semantic, ty).movesOwner()) target.binding_use else null;
        }

        /// Discovery and transfer must agree on the producer, including
        /// a result evaluated inside a sequence or a replacement commit.
        pub fn bindingWrite(self: Block, semantic: *const graph.GlobalSemanticGraph) ?BindingWrite {
            if (self.action != .statement) return null;
            const node = semantic.node(self.action.statement).content;
            const binding = switch (node) {
                .binding_declaration => |binding| binding,
                .assignment => |assignment| assignment.binding,
                .pointer_assignment => selectedBinding(semantic, self.action.statement) orelse return null,
                else => return null,
            };
            const value = switch (self.operand) {
                .original => switch (node) {
                    .binding_declaration => semantic.binding(binding).initialization orelse return null,
                    .assignment => |write| write.value,
                    .pointer_assignment => |write| write.value,
                    else => unreachable,
                },
                .result, .replacement => |value| value,
            };
            return .{ .binding = binding, .value = value };
        }
    };

    pub const Edge = struct {
        destination: usize,
        outcome: enum { unconditional, matched, unmatched },
    };

    /// Keep edge polarity even when one branch is absent. In particular,
    /// an exhaustive switch's final test has no unmatched continuation.
    pub fn edges(self: Flow, index: usize, buffer: *[2]Edge) []const Edge {
        const block = self.blocks[index];
        const conditional = block.cleanup == .variant or switch (block.action) {
            .condition, .select_variant => true,
            else => false,
        };
        var len: usize = 0;
        for (block.successors, 0..) |target, ordinal| {
            const destination = target orelse continue;
            buffer[len] = .{
                .destination = destination,
                .outcome = if (!conditional) .unconditional else if (ordinal == 0) .matched else .unmatched,
            };
            len += 1;
        }
        return buffer[0..len];
    }

    // A destructor and the guard around its payload share a path prefix.
    pub const CleanupStep = struct { field: u32, parent: ?u32 };
    cleanup_steps: []const CleanupStep = &.{},
    blocks: []const Block,
    entry: usize,
    normal_exit: usize = 0,
    return_exit: ?usize = null,

    pub fn lower(allocator: std.mem.Allocator, semantic: *const graph.GlobalSemanticGraph, body: graph.GlobalBlockId) !Flow {
        return lowerWithOperands(allocator, semantic, body, {});
    }

    pub fn lowerWithOperands(allocator: std.mem.Allocator, semantic: *const graph.GlobalSemanticGraph, body: graph.GlobalBlockId, demands: anytype) !Flow {
        var builder: Builder = .{ .allocator = allocator, .semantic = semantic };
        defer builder.blocks.deinit(allocator);
        defer builder.cleanup_steps.deinit(allocator);
        const terminal: Block = .{ .action = .none, .successors = .{ null, null } };
        const exit = try builder.append(terminal);
        const return_exit = try builder.append(terminal);
        builder.abort_exit = try builder.append(terminal);
        const start = try builder.lowerBlock(body, exit, return_exit, null);
        const entry = try builder.sequence(demands, start);
        const steps = try builder.cleanup_steps.toOwnedSlice(allocator);
        errdefer allocator.free(steps);
        return .{ .cleanup_steps = steps, .blocks = try builder.blocks.toOwnedSlice(allocator), .entry = entry, .normal_exit = exit, .return_exit = return_exit };
    }

    pub fn deinit(self: Flow, allocator: std.mem.Allocator) void {
        allocator.free(self.cleanup_steps);
        allocator.free(self.blocks);
    }
};

const Builder = struct {
    allocator: std.mem.Allocator,
    semantic: *const graph.GlobalSemanticGraph,
    cleanup_steps: std.ArrayList(Flow.CleanupStep) = .empty,
    blocks: std.ArrayList(Flow.Block) = .empty,
    abort_exit: ?usize = null,

    const LoopTargets = struct { on_break: usize, on_continue: usize };

    fn append(self: *Builder, block: Flow.Block) !usize {
        const index = self.blocks.items.len;
        try self.blocks.append(self.allocator, block);
        return index;
    }

    // Fix the control edges first. A producer runs on each visit to its
    // consumer, including short-circuit paths and loop back edges. Its result
    // is private to that use, even for a repeated semantic node.
    fn sequence(self: *Builder, demands: anytype, entry: usize) !usize {
        const starts = try self.allocator.alloc(usize, self.blocks.items.len);
        defer self.allocator.free(starts);
        for (starts, 0..) |*start, index| {
            const block = self.blocks.items[index];
            start.* = index;
            const root = switch (block.action) {
                // An indirect replacement has already scheduled its RHS
                // and captured destination before the old value's cleanup.
                .statement => |statement| if (block.bindingWrite(self.semantic)) |write|
                    write.value
                else if (block.operand == .replacement)
                    continue
                else
                    statement,
                .choice_value => |value| value,
                .condition => |condition| if (condition.choice_test) |test_value|
                    test_value.choice_value
                else
                    condition.expression,
                else => continue,
            };
            const use: Use = if (block.action == .condition and block.action.condition.choice_test != null) .operand else .destination;
            start.* = try self.sequenceOperands(demands, root, index, index, use);
        }
        // Only the original control edges enter a sequence. Its new internal
        // edges already point to the exact evaluation or consumer they need.
        for (self.blocks.items[0..starts.len]) |*block| {
            for (&block.successors) |*edge| if (edge.*) |to| {
                edge.* = starts[to];
            };
        }
        return starts[entry];
    }

    const Use = enum {
        // A whole call can write its result straight into this continuation.
        destination,
        // A nested call or linear transfer produces its own value.
        operand,
        // Evaluate address computations without loading the selected value.
        address,
        // A later operand can change storage before the enclosing operation.
        save,
        // Form a place before the next operand. Load its contents later.
        place,
    };

    // Build backwards, just like statement sequencing. Once a later argument
    // has a producer, finish each earlier argument before that producer runs.
    // Leave pure expressions inside their consumer whenever possible.
    fn sequenceOperands(self: *Builder, demands: anytype, root: graph.GlobalNodeId, consumer: usize, tail: usize, use: Use) anyerror!usize {
        const sem = self.semantic;
        const node = sem.node(root).content;
        const site = callProjection(sem, root).site;
        const producer = sem.node(site).content;
        const callee = if (producer == .function_call and producer.function_call.callee_value == null and
            sem.function(producer.function_call.callee).safety_primitive.checksBody()) producer.function_call.callee else null;
        const call = callee != null or producer == .virtual_call;
        const place = use == .place and !call and switch (node) {
            .binding_use, .dereference, .struct_field_access, .choice_payload_access, .array_index, .address_of => true,
            else => false,
        };
        const save = switch (node) {
            .int_literal, .float_literal, .char_literal, .bool_literal, .function_address => false,
            else => switch (use) {
                .destination => false,
                // Taking a subtree changes its carrier immediately. Leave
                // only the transferred value for the enclosing operation,
                // including a later argument naming a sibling or an alias.
                .operand, .address => call or (node == .move_value and
                    @import("value_shape.zig").transport(sem, sem.node(root).ty orelse return error.UnsupportedBody).movesOwner()),
                .save => true,
                .place => !place,
            },
        };
        const next = if (save) try self.append(.{
            .action = .{ .produce = .{ .expression = root, .consumer = consumer } },
            .successors = .{ tail, null },
        }) else tail;
        const target = if (save) next else consumer;
        if (producer == .function_call or producer == .virtual_call) {
            const arguments = if (producer == .virtual_call)
                sem.virtual_calls.items[@intFromEnum(producer.virtual_call)].input
            else
                producer.function_call.input;
            const input = sem.node(arguments).content;
            if (input != .struct_value_literal) return next;
            const fields = input.struct_value_literal.fields;
            return self.ordered(demands, sem.value_fields.items[fields.start..][0..fields.len], target, next, if (call) site else null);
        }
        return switch (node) {
            // Forming an address still evaluates the producers of its
            // place, including a call supplying the base reference.
            .address_of => |target_place| self.sequenceOperands(demands, target_place, target, next, .address),
            .dereference => |load| self.sequenceOperands(demands, load.pointer, target, next, if (place) .save else .operand),
            inline .struct_field_access, .choice_payload_access => |field| self.sequenceOperands(demands, field.value, target, next, if (place) .place else if (use == .address) .address else .operand),
            .array_index => |element| blk: {
                // Both backends form the receiver before the index. A
                // temporary holds a value. A place can change in between.
                const index = try self.sequenceOperands(demands, element.index, target, next, if (place or use == .address) .save else .operand);
                break :blk self.sequenceOperands(demands, element.array_ptr, target, index, if (place or index != next) .place else if (use == .address) .address else .operand);
            },
            .pointer_assignment => |write| self.sequenceOperands(demands, write.value, target, next, .operand),
            .move_value => |source| self.sequenceOperands(demands, source, target, next, if (use == .destination) .destination else .operand),
            .struct_value_literal => |literal| self.ordered(demands, sem.value_fields.items[literal.fields.start..][0..literal.fields.len], target, next, null),
            .choice_literal => |choice| if (choice.payload) |payload| self.sequenceOperands(demands, payload, target, next, .operand) else next,
            inline .binary_operation, .comparison => |binary| self.ordered(demands, &[_]graph.GlobalNodeId{ binary.left, binary.right }, target, next, null),
            .array_literal => |array| self.ordered(demands, sem.node_refs.items[array.elements.start..][0..array.elements.len], target, next, null),
            else => next,
        };
    }

    fn ordered(self: *Builder, demands: anytype, operands: anytype, consumer: usize, next: usize, call: ?graph.GlobalNodeId) !usize {
        var start = next;
        var i = operands.len;
        while (i != 0) {
            i -= 1;
            const operand = operands[i];
            const named = @TypeOf(operand) == graph.ValueField;
            const capture = start != next or (named and @TypeOf(demands) != void and call != null and try demands.captureArgument(call.?, operand));
            start = try self.sequenceOperands(demands, if (named) operand.value else operand, consumer, start, if (capture) .save else .operand);
        }
        return start;
    }

    fn leaveScope(self: *Builder, id: graph.GlobalBlockId, target: usize) !usize {
        return self.append(.{ .action = .{ .leave_scope = id }, .successors = .{ target, null } });
    }

    fn lowerBlock(self: *Builder, id: graph.GlobalBlockId, exit: usize, return_exit: usize, parent: ?LoopTargets) anyerror!usize {
        return self.lowerBlockInto(id, exit, return_exit, parent, null);
    }

    fn lowerBlockInto(self: *Builder, id: graph.GlobalBlockId, exit: usize, return_exit: usize, parent: ?LoopTargets, destination: ?graph.GlobalNodeId) anyerror!usize {
        const block = self.semantic.blocks.items[@intFromEnum(id)];
        const nodes = self.semantic.node_refs.items[block.nodes.start..][0..block.nodes.len];
        var next = try self.leaveScope(id, exit);
        const on_return = try self.leaveScope(id, return_exit);
        const loop: ?LoopTargets = if (parent) |targets| .{
            .on_break = try self.leaveScope(id, targets.on_break),
            .on_continue = try self.leaveScope(id, targets.on_continue),
        } else null;
        const result = block.ret_val;
        if (destination != null and result == null) return error.UnsupportedBody;
        // A detached result runs after the statements. An embedded result
        // runs in place, before any trailing cleanup, exactly once.
        if (result) |value| {
            if (std.mem.indexOfScalar(graph.GlobalNodeId, nodes, value) == null)
                next = try self.lowerResult(value, destination, next, on_return, loop);
        }
        var index = nodes.len;
        while (index != 0) {
            index -= 1;
            next = if (nodes[index] == result)
                try self.lowerResult(nodes[index], destination, next, on_return, loop)
            else
                try self.lowerNode(nodes[index], next, on_return, loop);
        }
        return next;
    }

    fn lowerResult(self: *Builder, value: graph.GlobalNodeId, destination: ?graph.GlobalNodeId, next: usize, on_return: usize, loop: ?LoopTargets) anyerror!usize {
        const statement = destination orelse return self.lowerNode(value, next, on_return, loop);
        const expression = self.semantic.node(value).content;
        if (expression == .value_sequence)
            return self.lowerBlockInto(expression.value_sequence, next, on_return, loop, statement);
        return self.append(.{
            .action = .{ .statement = statement },
            .operand = .{ .result = value },
            .successors = .{ next, null },
        });
    }

    // Expand only complete, unconditionally selected records. A destructor
    // supersedes its partial-storage fallback. Branching and repeated plans
    // must keep their discriminant or element guards.
    fn lowerFields(self: *Builder, id: graph.GlobalNodeId, fields: primitives.Range(graph.GlobalAutoDeinitFieldId), next: usize, parent: ?u32) anyerror!?usize {
        var entry = next;
        var index = fields.start + fields.len;
        while (index > fields.start) {
            index -= 1;
            const field = self.semantic.auto_deinit_fields.items[index];
            if (field.repeat_count != null) return null;
            const skip = entry;
            const step = std.math.cast(u32, self.cleanup_steps.items.len) orelse return error.GraphTooLarge;
            try self.cleanup_steps.append(self.allocator, .{ .field = index, .parent = parent });
            if (field.deinit_fn == null) {
                if (field.fields.len == 0) return null;
                entry = try self.lowerFields(id, field.fields, entry, step) orelse return null;
            } else {
                entry = try self.append(.{ .action = .{ .statement = id }, .cleanup = .{ .field = step }, .successors = .{ entry, null } });
            }
            if (field.is_variant) entry = try self.append(.{ .action = .{ .statement = id }, .cleanup = .{ .variant = step }, .successors = .{ entry, skip } });
        }
        return entry;
    }

    fn returnCleanup(self: *Builder, nodes: primitives.Range(graph.GlobalNodeId), on_return: usize, parent: ?LoopTargets) anyerror!usize {
        var target = on_return;
        const cleanup = self.semantic.node_refs.items[nodes.start..][0..nodes.len];
        var remaining = cleanup.len;
        while (remaining != 0) {
            remaining -= 1;
            target = try self.lowerNode(cleanup[remaining], target, on_return, parent);
        }
        return target;
    }

    fn lowerDestination(self: *Builder, write: graph.GlobalNodeId, phase: Flow.Block.DestinationPhase, next: usize) !usize {
        return self.append(.{ .action = .{ .destination = .{ .write = write, .phase = phase } }, .successors = .{ next, null } });
    }

    fn afterWrite(self: *Builder, write: graph.GlobalNodeId, next: usize) !usize {
        const node = self.semantic.node(write).content;
        if (node != .assignment or self.semantic.binding(node.assignment.binding).mutability != .constant) return next;
        return self.append(.{ .action = .{ .initialize_once = write }, .successors = .{ next, null } });
    }

    fn lowerNode(self: *Builder, id: graph.GlobalNodeId, next: usize, on_return: usize, parent: ?LoopTargets) anyerror!usize {
        const node = self.semantic.node(id);
        switch (node.content) {
            .binding_declaration => |binding| {
                if (self.semantic.binding(binding).initialization) |initializer| {
                    const value = self.semantic.node(initializer).content;
                    if (value == .value_sequence)
                        return self.lowerBlockInto(value.value_sequence, next, on_return, parent, id);
                    if (value == .error_propagation)
                        return self.lowerPropagation(value.error_propagation, binding, next, on_return, parent);
                }
                return self.append(.{ .action = .{ .statement = id }, .successors = .{ next, null } });
            },
            .auto_deinit_binding => |cleanup_id| {
                const cleanup = self.semantic.auto_deinits.items[@intFromEnum(cleanup_id)];
                const tail = try self.append(.{ .action = .{ .statement = id }, .successors = .{ next, null } });
                if (cleanup.deinit_fn != null or cleanup.fields.len == 0) return tail;
                const start = self.cleanup_steps.items.len;
                const entry = try self.lowerFields(id, cleanup.fields, tail, null) orelse {
                    self.cleanup_steps.shrinkRetainingCapacity(start);
                    self.blocks.shrinkRetainingCapacity(tail + 1);
                    return tail;
                };
                self.blocks.items[tail].cleanup = .finish;
                return entry;
            },
            .while_statement, .for_statement => {
                const loop = SemanticLoop.fromNode(node);
                const header = try self.append(.{ .action = .none, .successors = .{ null, null } });
                const increment = if (loop.control.increment) |advance| try self.lowerNode(advance, header, on_return, parent) else header;
                const body = try self.lowerBlock(loop.body, increment, on_return, .{ .on_break = next, .on_continue = increment });
                const condition = try self.lowerCondition(loop.control.condition, id, body, next);
                self.blocks.items[header].successors[0] = condition;
                return if (loop.initializer) |init| self.lowerNode(init, header, on_return, parent) else header;
            },
            .if_statement => |branch| {
                const take = try self.lowerBlock(branch.then_block, next, on_return, parent);
                const skip = if (branch.else_block) |other| try self.lowerBlock(other, next, on_return, parent) else next;
                return self.lowerCondition(branch.condition, id, take, skip);
            },
            .code_block, .value_sequence => |block| return self.lowerBlock(block, next, on_return, parent),
            .assignment => return self.append(.{ .action = .{ .statement = id }, .successors = .{ try self.afterWrite(id, next), null } }),
            .pointer_assignment => {
                if (Flow.Block.selectedBinding(self.semantic, id) == null)
                    return self.append(.{ .action = .{ .statement = id }, .successors = .{ next, null } });
                // A vacant destination has no old destructor. Initializing
                // its contents preserves the captured storage generation.
                const validate = try self.lowerDestination(id, .validate, next);
                const write = try self.append(.{ .action = .{ .statement = id }, .successors = .{ validate, null } });
                return self.lowerDestination(id, .capture, write);
            },
            .replacement => {
                const replacement = try @import("../global/replacement.zig").plan(self.semantic, id);
                const preparation = self.semantic.node(replacement.value).content.value_sequence;
                const block = self.semantic.blocks.items[@intFromEnum(preparation)];
                const nodes = self.semantic.node_refs.items[block.nodes.start..][0..block.nodes.len];
                // The commit consumes the prepared owner. Its trailing
                // guarded cleanup consequently sees a vacant temporary.
                var tail = try self.leaveScope(preparation, next);
                var remaining = nodes.len;
                while (remaining > 3) {
                    remaining -= 1;
                    tail = try self.lowerNode(nodes[remaining], tail, on_return, parent);
                }
                const commit = try self.append(.{
                    .action = .{ .statement = replacement.write },
                    .operand = .{ .replacement = replacement.result },
                    .successors = .{ try self.afterWrite(replacement.write, tail), null },
                });
                const cleanup = try self.lowerNode(nodes[1], commit, on_return, parent);
                if (self.semantic.node(replacement.write).content == .assignment)
                    return self.lowerNode(nodes[0], cleanup, on_return, parent);

                // Recheck the selected generation after evaluating the RHS
                // and before the old destructor can retire that generation.
                // A failed preparation never reaches this continuation.
                const before_cleanup = if (Flow.Block.selectedBinding(self.semantic, replacement.write) != null)
                    try self.lowerDestination(replacement.write, .validate, cleanup)
                else projected: {
                    if (self.blocks.items[cleanup].cleanup != .whole) return error.UnsupportedReplacement;
                    self.blocks.items[cleanup].cleanup = .{ .captured = replacement.write };
                    break :projected cleanup;
                };
                const prepare = try self.lowerNode(nodes[0], before_cleanup, on_return, parent);
                return self.lowerDestination(replacement.write, .capture, prepare);
            },
            .break_statement => return (parent orelse return error.InvalidLoopControl).on_break,
            .continue_statement => return (parent orelse return error.InvalidLoopControl).on_continue,
            // Execute the return value and explicit cleanup before retiring
            // lexical storage, then publish the normal return state.
            .return_statement => |ret| {
                var target = try self.returnCleanup(ret.cleanup, on_return, parent);
                if (ret.expression) |expression|
                    target = try self.lowerNode(expression, target, on_return, parent);
                return target;
            },
            .error_propagation => |index| return self.lowerPropagation(index, null, next, on_return, parent),
            .abort_statement => return self.append(.{ .action = .{ .statement = id }, .successors = .{ self.abort_exit, null } }),
            .switch_statement => |selection| return self.lowerSwitch(selection, next, on_return, parent),
            else => return self.append(.{ .action = .{ .statement = id }, .successors = .{ next, null } }),
        }
    }

    fn lowerPropagation(self: *Builder, id: graph.GlobalErrorPropagationId, binding: ?graph.GlobalBindingId, next: usize, on_return: usize, parent: ?LoopTargets) !usize {
        const propagation = self.semantic.error_propagations.items[@intFromEnum(id)];
        const failure = try self.returnCleanup(propagation.cleanup_nodes, on_return, parent);
        const branch = try self.append(.{
            .action = .{ .select_variant = .{
                .expression = propagation.errable_value,
                .variant = propagation.ok_variant,
                .payload_binding = binding,
                .payload_mode = .move,
                .payload_field = propagation.ok_value_field_index,
                .propagate = id,
            } },
            .successors = .{ next, failure },
        });
        return self.append(.{ .action = .{ .choice_value = propagation.errable_value }, .successors = .{ branch, null } });
    }

    fn lowerCondition(self: *Builder, expression: graph.GlobalNodeId, statement: graph.GlobalNodeId, take: usize, skip: usize) anyerror!usize {
        if (dataflow.constantCondition(self.semantic, expression)) |value| return if (value) take else skip;
        if (self.booleanLiteralComparison(expression)) |test_info| {
            return if (test_info.expected)
                self.lowerCondition(test_info.operand, statement, take, skip)
            else
                self.lowerCondition(test_info.operand, statement, skip, take);
        }
        switch (self.semantic.node(expression).content) {
            .comparison => |comparison| {
                if (self.isBooleanEquality(comparison)) {
                    const equal = if (comparison.operator == .equal) take else skip;
                    const unequal = if (comparison.operator == .equal) skip else take;
                    // Each path evaluates the RHS once. Keep it as a
                    // condition node instead of recursively expanding it
                    // twice when it is itself a compound expression.
                    const left_true = try self.conditionNode(comparison.right, statement, equal, unequal);
                    const left_false = try self.conditionNode(comparison.right, statement, unequal, equal);
                    return self.lowerCondition(comparison.left, statement, left_true, left_false);
                }
            },
            .logical_operation => |logic| {
                const right = try self.lowerCondition(logic.right, statement, take, skip);
                return switch (logic.operator) {
                    .and_ => self.lowerCondition(logic.left, statement, right, skip),
                    .or_ => self.lowerCondition(logic.left, statement, take, right),
                };
            },
            else => {},
        }
        return self.conditionNode(expression, statement, take, skip);
    }

    fn conditionNode(self: *Builder, expression: graph.GlobalNodeId, statement: graph.GlobalNodeId, take: usize, skip: usize) !usize {
        return self.append(.{
            .action = .{ .condition = .{
                .expression = expression,
                .statement = statement,
                .choice_test = self.conditionChoiceTest(expression, statement),
            } },
            .successors = .{ take, skip },
        });
    }

    fn isBooleanEquality(self: *const Builder, comparison: @FieldType(graph.Node.Content, "comparison")) bool {
        if (comparison.operator != .equal and comparison.operator != .not_equal) return false;
        for ([_]graph.GlobalNodeId{ comparison.left, comparison.right }) |id| {
            const ty = self.semantic.node(id).ty orelse return false;
            if (!types.isBuiltin(self.semantic, ty, .Bool)) return false;
        }
        return true;
    }

    fn booleanLiteralComparison(self: *const Builder, expression: graph.GlobalNodeId) ?struct { operand: graph.GlobalNodeId, expected: bool } {
        const node = self.semantic.node(expression).content;
        if (node != .comparison) return null;
        const comparison = node.comparison;
        if (comparison.operator != .equal and comparison.operator != .not_equal) return null;
        const operands = [2]graph.GlobalNodeId{ comparison.left, comparison.right };
        for (operands, 0..) |literal_id, index| {
            const literal = self.semantic.node(literal_id).content;
            if (literal != .bool_literal) continue;
            const operand = operands[1 - index];
            const ty = self.semantic.node(operand).ty orelse return null;
            if (!types.isBuiltin(self.semantic, ty, .Bool)) return null;
            return .{ .operand = operand, .expected = literal.bool_literal == (comparison.operator == .equal) };
        }
        return null;
    }

    fn conditionChoiceTest(self: *Builder, expression: graph.GlobalNodeId, statement: graph.GlobalNodeId) ?primitives.ChoiceTagTest(graph.Ids) {
        if (self.semantic.node(statement).content == .if_statement) {
            const branch = self.semantic.node(statement).content.if_statement;
            if (branch.condition == expression) if (branch.choice_test) |test_info| return test_info;
        }
        return choiceTestFromCondition(self.semantic, expression);
    }

    fn lowerSwitch(self: *Builder, id: graph.GlobalSwitchId, next: usize, on_return: usize, parent: ?LoopTargets) anyerror!usize {
        const selection = self.semantic.switches.items[@intFromEnum(id)];
        var unmatched: ?usize = if (selection.default_block) |default|
            try self.lowerBlock(default, next, on_return, parent)
        else if (selection.exhaustive)
            null
        else
            next;
        var remaining = selection.cases.len;
        while (remaining != 0) {
            remaining -= 1;
            const index = selection.cases.start + remaining;
            const case = self.semantic.switch_cases.items[index];
            const matched = try self.lowerBlock(case.body, next, on_return, parent);
            unmatched = try self.append(.{
                .action = .{ .select_variant = .{
                    .expression = selection.expression,
                    .variant = case.variant,
                    .payload_binding = case.payload_binding,
                    .payload_mode = case.payload_mode,
                } },
                .successors = .{ matched, unmatched },
            });
        }
        return self.append(.{ .action = .{ .choice_value = selection.expression }, .successors = .{ unmatched, null } });
    }
};

pub fn choiceTestFromCondition(semantic: *const graph.GlobalSemanticGraph, node_id: graph.GlobalNodeId) ?primitives.ChoiceTagTest(graph.Ids) {
    const comparison = switch (semantic.nodes.items[@intFromEnum(node_id)].content) {
        .comparison => |value| value,
        else => return null,
    };
    if (comparison.operator != .equal and comparison.operator != .not_equal) return null;

    var choice_node = comparison.left;
    var tag_node = comparison.right;
    const tag = switch (semantic.nodes.items[@intFromEnum(tag_node)].content) {
        .int_literal => |value| value,
        else => blk: {
            choice_node = comparison.right;
            tag_node = comparison.left;
            break :blk switch (semantic.nodes.items[@intFromEnum(tag_node)].content) {
                .int_literal => |value| value,
                else => return null,
            };
        },
    };

    const choice_type = semantic.nodes.items[@intFromEnum(choice_node)].ty orelse return null;
    const variants = types.variants(semantic, choice_type) orelse return null;
    for (0..variants.len) |offset| {
        const raw = variants.start + @as(u32, @intCast(offset));
        if (semantic.variants.items[raw].value != tag) continue;
        return .{
            .choice_value = choice_node,
            .choice_type = choice_type,
            .variant = @enumFromInt(raw),
            .then_has_variant = comparison.operator == .equal,
        };
    }
    return null;
}

test "safety structured flow routes continue through the increment and break past the loop" {
    const a = std.testing.allocator;
    var semantic: graph.GlobalSemanticGraph = .{};
    defer semantic.deinit(a);
    const source: @FieldType(graph.Node, "source") = .{ .file_index = 0, .offset = 0 };
    try semantic.nodes.appendSlice(a, &.{
        .{ .ty = null, .source = source, .content = .{ .binding_use = @enumFromInt(0) } },
        .{ .ty = null, .source = source, .content = .{ .bool_literal = false } },
        .{ .ty = null, .source = source, .content = .continue_statement },
        .{ .ty = null, .source = source, .content = .break_statement },
        .{ .ty = null, .source = source, .content = .{ .if_statement = .{
            .condition = @enumFromInt(0),
            .then_block = @enumFromInt(2),
            .else_block = @enumFromInt(3),
        } } },
        .{ .ty = null, .source = source, .content = .{ .for_statement = .{
            .init = null,
            .condition = @enumFromInt(0),
            .increment = @enumFromInt(1),
            .body = @enumFromInt(1),
        } } },
    });
    try semantic.node_refs.appendSlice(a, &.{ @enumFromInt(5), @enumFromInt(4), @enumFromInt(2), @enumFromInt(3) });
    for (0..4) |index| try semantic.blocks.append(a, .{ .nodes = .{ .start = @intCast(index), .len = 1 } });
    const flow = try Flow.lower(a, &semantic, @enumFromInt(0));
    defer flow.deinit(a);
    const header = flow.blocks[flow.blocks[flow.entry].successors[0].?];
    const branch = flow.blocks[header.successors[0].?];
    const continue_inner = flow.blocks[branch.successors[0].?];
    const continue_body = flow.blocks[continue_inner.successors[0].?];
    try std.testing.expectEqual(@as(graph.GlobalBlockId, @enumFromInt(2)), continue_inner.action.leave_scope);
    try std.testing.expectEqual(@as(graph.GlobalBlockId, @enumFromInt(1)), continue_body.action.leave_scope);
    const increment = flow.blocks[continue_body.successors[0].?];
    try std.testing.expectEqual(@as(graph.GlobalNodeId, @enumFromInt(1)), increment.action.statement);
    try std.testing.expectEqual(flow.entry, increment.successors[0].?);
    const break_inner = flow.blocks[branch.successors[1].?];
    const break_body = flow.blocks[break_inner.successors[0].?];
    try std.testing.expectEqual(@as(graph.GlobalBlockId, @enumFromInt(3)), break_inner.action.leave_scope);
    try std.testing.expectEqual(@as(graph.GlobalBlockId, @enumFromInt(1)), break_body.action.leave_scope);
    try std.testing.expectEqual(header.successors[1], break_body.successors[0]);
    const outer_exit = flow.blocks[header.successors[1].?];
    try std.testing.expectEqual(@as(graph.GlobalBlockId, @enumFromInt(0)), outer_exit.action.leave_scope);
    try std.testing.expectEqual(flow.normal_exit, outer_exit.successors[0].?);
}

test "safety structured return retires nested storage before publishing the exit" {
    const a = std.testing.allocator;
    var semantic: graph.GlobalSemanticGraph = .{};
    defer semantic.deinit(a);
    const source: @FieldType(graph.Node, "source") = .{ .file_index = 0, .offset = 0 };
    try semantic.nodes.appendSlice(a, &.{
        .{ .ty = null, .source = source, .content = .{ .code_block = @enumFromInt(1) } },
        .{ .ty = null, .source = source, .content = .{ .return_statement = .{ .expression = @enumFromInt(2), .cleanup = .{ .start = 2, .len = 1 } } } },
        .{ .ty = null, .source = source, .content = .{ .bool_literal = true } },
        .{ .ty = null, .source = source, .content = .{ .bool_literal = false } },
    });
    try semantic.node_refs.appendSlice(a, &.{ @enumFromInt(0), @enumFromInt(1), @enumFromInt(3) });
    try semantic.blocks.appendSlice(a, &.{
        .{ .nodes = .{ .start = 0, .len = 1 } },
        .{ .nodes = .{ .start = 1, .len = 1 } },
    });
    const flow = try Flow.lower(a, &semantic, @enumFromInt(0));
    defer flow.deinit(a);
    const expression = flow.blocks[flow.entry];
    try std.testing.expectEqual(@as(graph.GlobalNodeId, @enumFromInt(2)), expression.action.statement);
    const cleanup = flow.blocks[expression.successors[0].?];
    try std.testing.expectEqual(@as(graph.GlobalNodeId, @enumFromInt(3)), cleanup.action.statement);
    const inner = flow.blocks[cleanup.successors[0].?];
    const outer = flow.blocks[inner.successors[0].?];
    try std.testing.expectEqual(@as(graph.GlobalBlockId, @enumFromInt(1)), inner.action.leave_scope);
    try std.testing.expectEqual(@as(graph.GlobalBlockId, @enumFromInt(0)), outer.action.leave_scope);
    try std.testing.expectEqual(flow.return_exit, outer.successors[0]);
    try std.testing.expect(flow.return_exit.? != flow.normal_exit);
}

test "safety structured switch preserves case identity and evaluates its subject once" {
    const a = std.testing.allocator;
    var semantic: graph.GlobalSemanticGraph = .{};
    defer semantic.deinit(a);
    const source: @FieldType(graph.Node, "source") = .{ .file_index = 0, .offset = 0 };
    try semantic.nodes.appendSlice(a, &.{
        .{ .ty = null, .source = source, .content = .{ .bool_literal = true } },
        .{ .ty = null, .source = source, .content = .{ .switch_statement = @enumFromInt(0) } },
        .{ .ty = null, .source = source, .content = .abort_statement },
    });
    try semantic.node_refs.appendSlice(a, &.{ @enumFromInt(1), @enumFromInt(2) });
    try semantic.blocks.appendSlice(a, &.{
        .{ .nodes = .{ .start = 0, .len = 1 } },
        .{ .nodes = .{ .start = 1, .len = 1 } },
    });
    try semantic.switch_cases.append(a, .{
        .value = @enumFromInt(0),
        .variant = @enumFromInt(0),
        .body = @enumFromInt(1),
        .payload_binding = @enumFromInt(0),
    });
    try semantic.switches.append(a, .{
        .expression = @enumFromInt(0),
        .cases = .{ .start = 0, .len = 1 },
        .default_block = null,
        .exhaustive = true,
    });
    const flow = try Flow.lower(a, &semantic, @enumFromInt(0));
    defer flow.deinit(a);
    const entry = flow.blocks[flow.entry];
    const case = flow.blocks[entry.successors[0].?];
    try std.testing.expectEqual(@as(graph.GlobalNodeId, @enumFromInt(0)), entry.action.choice_value);
    try std.testing.expectEqual(@as(graph.GlobalVariantId, @enumFromInt(0)), case.action.select_variant.variant);
    try std.testing.expectEqual(@as(graph.GlobalBindingId, @enumFromInt(0)), case.action.select_variant.payload_binding.?);
    var edge_buffer: [2]Flow.Edge = undefined;
    const dispatch_edges = flow.edges(flow.entry, &edge_buffer);
    try std.testing.expectEqual(@as(usize, 1), dispatch_edges.len);
    try std.testing.expectEqual(.unconditional, dispatch_edges[0].outcome);
    const case_edges = flow.edges(entry.successors[0].?, &edge_buffer);
    try std.testing.expectEqual(@as(usize, 1), case_edges.len);
    try std.testing.expectEqual(.matched, case_edges[0].outcome);
    try std.testing.expectEqual(null, case.successors[1]);
    const abort = flow.blocks[case.successors[0].?];
    try std.testing.expectEqual(@as(graph.GlobalNodeId, @enumFromInt(2)), abort.action.statement);
    try std.testing.expect(abort.successors[0].? != 0);
    try std.testing.expectEqual([2]?usize{ null, null }, flow.blocks[abort.successors[0].?].successors);
}

test "safety structured conditions route short circuit edges around the right operand" {
    const a = std.testing.allocator;
    var semantic: graph.GlobalSemanticGraph = .{};
    defer semantic.deinit(a);
    const source: @FieldType(graph.Node, "source") = .{ .file_index = 0, .offset = 0 };
    try semantic.nodes.appendSlice(a, &.{
        .{ .ty = null, .source = source, .content = .{ .binding_use = @enumFromInt(0) } },
        .{ .ty = null, .source = source, .content = .{ .binding_use = @enumFromInt(1) } },
        .{ .ty = null, .source = source, .content = .{ .logical_operation = .{ .operator = .and_, .left = @enumFromInt(0), .right = @enumFromInt(1) } } },
    });
    var builder: Builder = .{ .allocator = a, .semantic = &semantic };
    defer builder.blocks.deinit(a);
    const take = try builder.append(.{ .action = .none, .successors = .{ null, null } });
    const skip = try builder.append(.{ .action = .none, .successors = .{ null, null } });
    for ([_]bool{ true, false }) |is_and| {
        semantic.nodes.items[2].content.logical_operation.operator = if (is_and) .and_ else .or_;
        const entry = try builder.lowerCondition(@enumFromInt(2), @enumFromInt(2), take, skip);
        const left = builder.blocks.items[entry];
        const right = builder.blocks.items[left.successors[if (is_and) 0 else 1].?];
        try std.testing.expectEqual(@as(graph.GlobalNodeId, @enumFromInt(0)), left.action.condition.expression);
        try std.testing.expectEqual(@as(graph.GlobalNodeId, @enumFromInt(1)), right.action.condition.expression);
        try std.testing.expectEqual(if (is_and) skip else take, left.successors[if (is_and) 1 else 0].?);
        try std.testing.expectEqual([2]?usize{ take, skip }, right.successors);
    }
}

test "safety structured false conjunction bypasses an unreachable right operand" {
    const a = std.testing.allocator;
    var semantic: graph.GlobalSemanticGraph = .{};
    defer semantic.deinit(a);
    const source: @FieldType(graph.Node, "source") = .{ .file_index = 0, .offset = 0 };
    try semantic.nodes.appendSlice(a, &.{
        .{ .ty = null, .source = source, .content = .{ .bool_literal = false } },
        .{ .ty = null, .source = source, .content = .{ .binding_use = @enumFromInt(0) } },
        .{ .ty = null, .source = source, .content = .{ .logical_operation = .{ .operator = .and_, .left = @enumFromInt(0), .right = @enumFromInt(1) } } },
    });
    var builder: Builder = .{ .allocator = a, .semantic = &semantic };
    defer builder.blocks.deinit(a);
    const take = try builder.append(.{ .action = .none, .successors = .{ null, null } });
    const skip = try builder.append(.{ .action = .none, .successors = .{ null, null } });
    try std.testing.expectEqual(skip, try builder.lowerCondition(@enumFromInt(2), @enumFromInt(2), take, skip));
    const loop: SemanticLoop = .{ .body = @enumFromInt(0), .control = .{ .condition = @enumFromInt(2) } };
    try std.testing.expect(loop.bodyIsUnreachable(&semantic));

    semantic.nodes.items[2].content.logical_operation.left = @enumFromInt(1);
    semantic.nodes.items[2].content.logical_operation.right = @enumFromInt(0);
    try std.testing.expectEqual(null, loop.literalCondition(&semantic));
    try std.testing.expect(!loop.bodyIsUnreachable(&semantic));
}

test "safety structured effects execute sequence results once before leaving scope" {
    const allocator = std.testing.allocator;
    var semantic: graph.GlobalSemanticGraph = .{};
    defer semantic.deinit(allocator);
    const source: @FieldType(graph.Node, "source") = .{ .file_index = 0, .offset = 0 };
    try semantic.nodes.appendSlice(allocator, &.{
        .{ .source = source, .ty = null, .content = .{ .value_sequence = @enumFromInt(1) } },
        .{ .source = source, .ty = null, .content = .{ .bool_literal = true } },
        .{ .source = source, .ty = null, .content = .{ .bool_literal = false } },
    });
    try semantic.node_refs.appendSlice(allocator, &.{ @enumFromInt(0), @enumFromInt(1), @enumFromInt(2) });
    try semantic.blocks.appendSlice(allocator, &.{
        .{ .nodes = .{ .start = 0, .len = 1 } },
        .{ .nodes = .{ .start = 1, .len = 2 }, .ret_val = @enumFromInt(1) },
    });
    const flow = try Flow.lower(allocator, &semantic, @enumFromInt(0));
    defer flow.deinit(allocator);
    const result = flow.blocks[flow.entry];
    try std.testing.expectEqual(@as(graph.GlobalNodeId, @enumFromInt(1)), result.action.statement);
    const tail = flow.blocks[result.successors[0].?];
    try std.testing.expectEqual(@as(graph.GlobalNodeId, @enumFromInt(2)), tail.action.statement);
    try std.testing.expectEqual(@as(graph.GlobalBlockId, @enumFromInt(1)), flow.blocks[tail.successors[0].?].action.leave_scope);
}

test "compositional sequence binds the result at its evaluation point before cleanup" {
    const allocator = std.testing.allocator;
    var semantic: graph.GlobalSemanticGraph = .{};
    defer semantic.deinit(allocator);
    const source: @FieldType(graph.Node, "source") = .{ .file_index = 0, .offset = 0 };
    const destination: graph.GlobalBindingId = @enumFromInt(0);
    const result: graph.GlobalNodeId = @enumFromInt(2);
    try semantic.bindings.append(allocator, .{
        .source = source,
        .name = try semantic.addString(allocator, "value"),
        .ty = @enumFromInt(0),
        .mutability = .constant,
        .initialization = @enumFromInt(1),
    });
    try semantic.nodes.appendSlice(allocator, &.{
        .{ .source = source, .ty = null, .content = .{ .binding_declaration = destination } },
        .{ .source = source, .ty = null, .content = .{ .value_sequence = @enumFromInt(1) } },
        .{ .source = source, .ty = null, .content = .{ .bool_literal = true } },
        .{ .source = source, .ty = null, .content = .{ .bool_literal = false } },
    });
    try semantic.node_refs.appendSlice(allocator, &.{ @enumFromInt(0), result, @enumFromInt(3) });
    try semantic.blocks.appendSlice(allocator, &.{
        .{ .nodes = .{ .start = 0, .len = 1 } },
        .{ .nodes = .{ .start = 1, .len = 2 }, .ret_val = result },
    });
    for ([_]bool{ true, false }) |embedded| {
        if (!embedded) semantic.blocks.items[1].nodes = .{ .start = 2, .len = 1 };
        const flow = try Flow.lower(allocator, &semantic, @enumFromInt(0));
        defer flow.deinit(allocator);
        const first = flow.blocks[flow.entry];
        const second = flow.blocks[first.successors[0].?];
        const write = (if (embedded) first else second).bindingWrite(&semantic).?;
        try std.testing.expectEqual(destination, write.binding);
        try std.testing.expectEqual(result, write.value);
        try std.testing.expectEqual(@as(graph.GlobalNodeId, @enumFromInt(3)), (if (embedded) second else first).action.statement);
        try std.testing.expectEqual(@as(graph.GlobalBlockId, @enumFromInt(1)), flow.blocks[second.successors[0].?].action.leave_scope);
    }
}
