//! Experimental deterministic symbolic summaries. Decision nodes share
//! predicates across writes. Overlapping distinct outcomes need a relation
//! beyond this representation.
const std = @import("std");
const Slot = @import("guarded_transformer.zig").Slot;

pub const Formula = enum(u32) { no, yes, _ };
const Node = struct { slot: Slot, low: Formula, high: Formula };
const RelationPair = struct { first: Formula, second: Formula };
const Key = struct { condition: Formula, yes: Formula, no: Formula };
pub const Write = struct { slot: Slot, value: Formula };

pub const Context = struct {
    allocator: std.mem.Allocator,
    nodes: std.AutoArrayHashMapUnmanaged(Node, void) = .empty,
    decisions: std.AutoHashMapUnmanaged(Key, Formula) = .empty,

    relation_scratch: std.AutoHashMapUnmanaged(RelationPair, Formula) = .empty,

    pub fn deinit(self: *Context) void {
        self.relation_scratch.deinit(self.allocator);
        self.nodes.deinit(self.allocator);
        self.decisions.deinit(self.allocator);
    }

    pub fn node(self: *const Context, id: Formula) ?Node {
        const index = @intFromEnum(id);
        return if (index < 2) null else self.nodes.keys()[index - 2];
    }

    fn intern(self: *Context, value: Node) !Formula {
        if (value.low == value.high) return value.low;
        const result = try self.nodes.getOrPut(self.allocator, value);
        return @enumFromInt(result.index + 2);
    }

    /// Copy a set of published roots into a separate decision context.
    /// The destination shares common subgraphs across all copied roots.
    /// Root IDs in the caller are replaced only after a successful copy.
    pub fn copyRoots(self: *const Context, destination: *Context, roots: []Formula) !void {
        std.debug.assert(self != destination);
        var copy: RootCopy = .{ .source = self, .destination = destination };
        defer copy.memo.deinit(destination.allocator);
        const mapped = try destination.allocator.alloc(Formula, roots.len);
        defer destination.allocator.free(mapped);
        for (roots, mapped) |root, *out| out.* = try copy.formula(root);
        @memcpy(roots, mapped);
    }

    const RootCopy = struct {
        source: *const Context,
        destination: *Context,
        memo: std.AutoHashMapUnmanaged(Formula, Formula) = .empty,

        fn formula(self: *RootCopy, root: Formula) error{OutOfMemory}!Formula {
            const original = self.source.node(root) orelse return root;
            if (self.memo.get(root)) |mapped| return mapped;
            const low = try self.formula(original.low);
            const high = try self.formula(original.high);
            const mapped = try self.destination.intern(.{ .slot = original.slot, .low = low, .high = high });
            try self.memo.put(self.destination.allocator, root, mapped);
            return mapped;
        }
    };

    pub fn variable(self: *Context, slot: Slot) !Formula {
        return self.intern(.{ .slot = slot, .low = .no, .high = .yes });
    }

    fn child(self: *const Context, formula: Formula, slot: Slot, high: bool) Formula {
        const value = self.node(formula) orelse return formula;
        if (value.slot != slot) return formula;
        return if (high) value.high else value.low;
    }

    pub fn select(self: *Context, condition: Formula, yes: Formula, no: Formula) error{OutOfMemory}!Formula {
        if (condition == .yes or yes == no) return yes;
        if (condition == .no) return no;
        if (yes == .yes and no == .no) return condition;
        const key: Key = .{ .condition = condition, .yes = yes, .no = no };
        if (self.decisions.get(key)) |result| return result;
        var slot = self.node(condition).?.slot;
        for ([_]Formula{ yes, no }) |formula| if (self.node(formula)) |value| {
            if (@intFromEnum(value.slot) < @intFromEnum(slot)) slot = value.slot;
        };
        const low = try self.select(self.child(condition, slot, false), self.child(yes, slot, false), self.child(no, slot, false));
        const high = try self.select(self.child(condition, slot, true), self.child(yes, slot, true), self.child(no, slot, true));
        const result = try self.intern(.{ .slot = slot, .low = low, .high = high });
        try self.decisions.put(self.allocator, key, result);
        return result;
    }

    pub fn evaluate(self: *const Context, formula: Formula, input: anytype) bool {
        var current = formula;
        while (self.node(current)) |value|
            current = if (input.read(value.slot)) value.high else value.low;
        return current == .yes;
    }
    pub const Truth = enum { no, yes, either };

    /// Evaluate a local condition without substituting or interning nodes.
    /// Unknown predicates are independent possibilities, so any correlation
    /// supplied only by the caller may make this answer less precise.
    /// Scratch belongs to one evaluation and can be reused across calls.
    pub fn evaluatePartial(
        self: *const Context,
        root: Formula,
        input: anytype,
        scratch: *std.AutoHashMapUnmanaged(Formula, Truth),
        allocator: std.mem.Allocator,
    ) !Truth {
        scratch.clearRetainingCapacity();
        return self.partial(root, input, scratch, allocator);
    }

    fn partial(
        self: *const Context,
        root: Formula,
        input: anytype,
        scratch: *std.AutoHashMapUnmanaged(Formula, Truth),
        allocator: std.mem.Allocator,
    ) error{OutOfMemory}!Truth {
        const value = self.node(root) orelse return if (root == .yes) .yes else .no;
        if (scratch.get(root)) |truth| return truth;
        const truth: Truth = if (input.read(value.slot)) |known|
            try self.partial(if (known) value.high else value.low, input, scratch, allocator)
        else blk: {
            const low = try self.partial(value.low, input, scratch, allocator);
            if (low == .either) break :blk .either;
            const high = try self.partial(value.high, input, scratch, allocator);
            break :blk if (low == high) low else .either;
        };
        try scratch.put(allocator, root, truth);
        return truth;
    }
};

pub const Transformer = struct {
    returns: Formula = .yes,
    violates: Formula = .no,
    /// Sorted unique slots. All write formulas refer to the same entry.
    writes: []const Write = &.{},

    /// Rebind an already normalized transformer. The producer must retain
    /// all separation assumptions used to construct it, including those
    /// arising from ordered intermediate reads. Caller coordinates denote
    /// exact cells that are either identical or disjoint.
    pub fn instantiate(self: Transformer, mapping: []const Slot, distinct: []const [2]Slot, context: *Context, allocator: std.mem.Allocator) !Transformer {
        var renaming: Renaming = .{ .context = context, .mapping = mapping };
        defer renaming.memo.deinit(context.allocator);
        for (distinct) |pair| {
            if (try renaming.resolve(pair[0]) == try renaming.resolve(pair[1])) return error.UnprovedSeparation;
        }
        const returns = try renaming.apply(self.returns);
        const violates = try renaming.apply(self.violates);
        if (returns == .no) return .{ .returns = returns, .violates = violates };

        var writes: std.ArrayList(Write) = .empty;
        defer writes.deinit(allocator);
        for (self.writes) |write| {
            const slot = try renaming.resolve(write.slot);
            const value = try renaming.apply(write.value);
            try writes.append(allocator, .{ .slot = slot, .value = value });
        }
        std.mem.sortUnstable(Write, writes.items, {}, struct {
            fn lessThan(_: void, left: Write, right: Write) bool {
                return @intFromEnum(left.slot) < @intFromEnum(right.slot);
            }
        }.lessThan);
        var kept: usize = 0;
        var start: usize = 0;
        while (start < writes.items.len) {
            const current = writes.items[start];
            var end = start + 1;
            while (end < writes.items.len and writes.items[end].slot == current.slot) : (end += 1) {
                const other = writes.items[end].value;
                const disagreement = try context.select(current.value, try context.select(other, .no, .yes), other);
                if (try context.select(returns, disagreement, .no) != .no) return error.ConflictingAliasedWrites;
            }
            if (current.value != try context.variable(current.slot)) {
                writes.items[kept] = current;
                kept += 1;
            }
            start = end;
        }
        writes.shrinkRetainingCapacity(kept);
        return .{ .returns = returns, .violates = violates, .writes = try writes.toOwnedSlice(allocator) };
    }

    pub fn branch(condition: Formula, yes: Transformer, no: Transformer, context: *Context, allocator: std.mem.Allocator) !Transformer {
        const returns = try context.select(condition, yes.returns, no.returns);
        const violates = try context.select(condition, yes.violates, no.violates);
        if (returns == .no) return .{ .returns = returns, .violates = violates };

        // The output value matters only on returning paths.
        const selects_yes = try context.select(condition, yes.returns, .no);
        if (selects_yes == .no) return .{ .returns = returns, .violates = violates, .writes = no.writes };
        if (selects_yes == returns) return .{ .returns = returns, .violates = violates, .writes = yes.writes };

        var writes: std.ArrayList(Write) = .empty;
        defer writes.deinit(allocator);
        var left: usize = 0;
        var right: usize = 0;
        while (left < yes.writes.len or right < no.writes.len) {
            const slot = if (right == no.writes.len or (left < yes.writes.len and @intFromEnum(yes.writes[left].slot) < @intFromEnum(no.writes[right].slot)))
                yes.writes[left].slot
            else
                no.writes[right].slot;
            const entry = try context.variable(slot);
            const when_yes = if (left < yes.writes.len and yes.writes[left].slot == slot) value: {
                defer left += 1;
                break :value yes.writes[left].value;
            } else entry;
            const when_no = if (right < no.writes.len and no.writes[right].slot == slot) value: {
                defer right += 1;
                break :value no.writes[right].value;
            } else entry;
            const value = try context.select(condition, when_yes, when_no);
            if (value != entry) try writes.append(allocator, .{ .slot = slot, .value = value });
        }
        return .{ .returns = returns, .violates = violates, .writes = try writes.toOwnedSlice(allocator) };
    }

    pub fn then(first: Transformer, second: Transformer, context: *Context, allocator: std.mem.Allocator) !Transformer {
        var substitution: Substitution = .{ .context = context, .writes = first.writes };
        defer substitution.memo.deinit(context.allocator);
        const returns = try context.select(first.returns, try substitution.apply(second.returns), .no);
        const violates = try context.select(first.violates, .yes, try context.select(first.returns, try substitution.apply(second.violates), .no));
        if (returns == .no) return .{ .returns = returns, .violates = violates };

        var writes: std.ArrayList(Write) = .empty;
        defer writes.deinit(allocator);
        var left: usize = 0;
        var right: usize = 0;
        while (left < first.writes.len or right < second.writes.len) {
            if (right == second.writes.len or (left < first.writes.len and @intFromEnum(first.writes[left].slot) < @intFromEnum(second.writes[right].slot))) {
                try writes.append(allocator, first.writes[left]);
                left += 1;
                continue;
            }
            const write = second.writes[right];
            right += 1;
            if (left < first.writes.len and first.writes[left].slot == write.slot) left += 1;
            const value = try substitution.apply(write.value);
            if (value != try context.variable(write.slot))
                try writes.append(allocator, .{ .slot = write.slot, .value = value });
        }
        return .{ .returns = returns, .violates = violates, .writes = try writes.toOwnedSlice(allocator) };
    }
};

const Renaming = struct {
    context: *Context,
    mapping: []const Slot,
    phased: bool = false,
    memo: std.AutoHashMapUnmanaged(Formula, Formula) = .empty,

    fn resolve(self: *const Renaming, slot: Slot) error{MissingCoordinate}!Slot {
        const index = @intFromEnum(slot);
        const cell = if (self.phased) index / 3 else index;
        if (cell >= self.mapping.len) return error.MissingCoordinate;
        const mapped = self.mapping[cell];
        return if (self.phased) Relation.coordinate(mapped, @enumFromInt(index % 3)) else mapped;
    }

    fn precedes(self: *const Renaming, slot: Slot, child: Formula) bool {
        const node = self.context.node(child) orelse return true;
        return @intFromEnum(slot) < @intFromEnum(node.slot);
    }

    fn apply(self: *Renaming, formula: Formula) error{ OutOfMemory, MissingCoordinate }!Formula {
        const node = self.context.node(formula) orelse return formula;
        if (self.memo.get(formula)) |cached| return cached;
        const slot = try self.resolve(node.slot);
        const high = try self.apply(node.high);
        const low = try self.apply(node.low);
        const result = if (high == low)
            high
        else if (self.precedes(slot, high) and self.precedes(slot, low))
            try self.context.intern(.{ .slot = slot, .high = high, .low = low })
        else
            try self.context.select(try self.context.variable(slot), high, low);
        try self.memo.put(self.context.allocator, formula, result);
        return result;
    }
};

const Substitution = struct {
    context: *Context,
    writes: []const Write,
    memo: std.AutoHashMapUnmanaged(Formula, Formula) = .empty,

    fn apply(self: *Substitution, formula: Formula) error{OutOfMemory}!Formula {
        if (self.writes.len == 0) return formula;
        const node = self.context.node(formula) orelse return formula;
        if (self.memo.get(formula)) |existing| return existing;
        const replacement = for (self.writes) |write| {
            if (write.slot == node.slot) break write.value;
        } else try self.context.variable(node.slot);
        const result = try self.context.select(replacement, try self.apply(node.high), try self.apply(node.low));
        try self.memo.put(self.context.allocator, formula, result);
        return result;
    }
};

/// A finite relation over an explicit footprint. Each coordinate has an
/// input, intermediate and output variable in a shared decision context.
/// Returned states and violations are independent, including across join.
/// Operands must share the same footprint and decision context. The
/// footprint is sorted, unique and includes every read and write coordinate.
pub const Relation = struct {
    returns: Formula = .no,
    violates: Formula = .no,

    pub const Phase = enum(u2) { input, intermediate, output };

    pub fn decodeCoordinate(encoded: Slot) struct { slot: Slot, phase: Phase } {
        const index = @intFromEnum(encoded);
        return .{ .slot = @enumFromInt(index / 3), .phase = @enumFromInt(index % 3) };
    }

    pub fn coordinate(slot: Slot, phase: Phase) Slot {
        const index = @intFromEnum(slot);
        return @enumFromInt(index * 3 + @intFromEnum(phase));
    }

    pub fn fromTransformer(transformer: Transformer, footprint: []const Slot, context: *Context) !Relation {
        var relation: Relation = .{
            .returns = try rewrite(context, transformer.returns, .lift_input),
            .violates = try rewrite(context, transformer.violates, .lift_input),
        };
        // Build the frame from higher to lower coordinates. Prepending
        // an identity pair shares the suffix instead of rebuilding a prefix.
        var remaining = footprint.len;
        var writes = transformer.writes.len;
        while (remaining != 0) {
            remaining -= 1;
            const slot = footprint[remaining];
            if (writes != 0 and transformer.writes[writes - 1].slot == slot) {
                writes -= 1;
                const value = try rewrite(context, transformer.writes[writes].value, .lift_input);
                const output = try context.variable(coordinate(slot, .output));
                const matches = try context.select(output, value, try context.select(value, .no, .yes));
                relation.returns = try context.select(matches, relation.returns, .no);
            } else {
                const output = coordinate(slot, .output);
                const input = try context.variable(coordinate(slot, .input));
                const low = try context.select(try context.variable(output), .no, relation.returns);
                const high = try context.select(try context.variable(output), relation.returns, .no);
                relation.returns = try context.select(input, high, low);
            }
        }
        if (writes != 0) return error.MissingWriteCoordinate;
        return relation;
    }

    /// Move a cleanup obligation between exact cells. Authority is a
    /// predicate over the same entry coordinates as the custody bits.
    pub fn moveCustody(source: Slot, destination: Slot, authority: Formula, footprint: []const Slot, context: *Context) !Relation {
        var writes: [2]Write = undefined;
        const effect = try custodyMoveEffect(source, destination, authority, &writes, context);
        return fromTransformer(effect, footprint, context);
    }

    pub fn custodyMoveEffect(source: Slot, destination: Slot, authority: Formula, writes: *[2]Write, context: *Context) !Transformer {
        if (source == destination) return error.UnprovedSeparation;
        const source_owned = try context.variable(source);
        const destination_owned = try context.variable(destination);
        const source_ready = try context.select(destination_owned, .no, source_owned);
        const ready = try context.select(authority, source_ready, .no);
        const clear: Write = .{ .slot = source, .value = .no };
        const fill: Write = .{ .slot = destination, .value = .yes };
        writes.* = if (@intFromEnum(source) < @intFromEnum(destination))
            [2]Write{ clear, fill }
        else
            [2]Write{ fill, clear };
        return .{
            .returns = ready,
            .violates = try context.select(ready, .no, .yes),
            .writes = writes,
        };
    }

    pub const Dependency = struct { value: Slot, domain: Slot };

    /// Accumulate may-dependencies as one simultaneous update. Several
    /// value atoms can contribute to the same domain coordinate.
    pub fn retainDependencies(dependencies: []const Dependency, footprint: []const Slot, context: *Context) !Relation {
        const allocator = context.allocator;
        var by_domain: std.AutoHashMapUnmanaged(Slot, Formula) = .empty;
        defer by_domain.deinit(allocator);
        for (dependencies) |dependency| {
            const entry = try by_domain.getOrPut(allocator, dependency.domain);
            const old = if (entry.found_existing) entry.value_ptr.* else try context.variable(dependency.domain);
            entry.value_ptr.* = try context.select(try context.variable(dependency.value), .yes, old);
        }
        const writes = try allocator.alloc(Write, by_domain.count());
        defer allocator.free(writes);
        var entries = by_domain.iterator();
        for (writes) |*write| {
            const entry = entries.next().?;
            write.* = .{ .slot = entry.key_ptr.*, .value = entry.value_ptr.* };
        }
        std.mem.sortUnstable(Write, writes, {}, struct {
            fn lessThan(_: void, left: Write, right: Write) bool {
                return @intFromEnum(left.slot) < @intFromEnum(right.slot);
            }
        }.lessThan);
        return fromTransformer(.{ .writes = writes }, footprint, context);
    }

    /// Bind exact, disjoint formal cells to caller coordinates and include
    /// identity on the rest of the caller frame. A relation constructed
    /// over distinct formal cells cannot be rebound to overlapping cells:
    /// even a formal frame row can otherwise constrain a callee write.
    pub fn instantiate(self: Relation, formal_to_caller: []const Slot, caller_footprint: []const Slot, context: *Context) !Relation {
        const allocator = context.allocator;
        var bound: std.AutoHashMapUnmanaged(Slot, void) = .empty;
        defer bound.deinit(allocator);
        for (formal_to_caller) |slot| {
            if ((try bound.getOrPut(allocator, slot)).found_existing) return error.UnprovedSeparation;
        }
        var untouched: std.ArrayList(Slot) = .empty;
        defer untouched.deinit(allocator);
        var matched: usize = 0;
        for (caller_footprint, 0..) |slot, index| {
            if (index != 0 and @intFromEnum(caller_footprint[index - 1]) >= @intFromEnum(slot))
                return error.InvalidFootprint;
            if (@intFromEnum(slot) > (std.math.maxInt(u32) - 2) / 3) return error.InvalidFootprint;
            if (bound.contains(slot)) matched += 1 else try untouched.append(allocator, slot);
        }
        if (matched != formal_to_caller.len) return error.MissingCoordinate;

        return (try self.renameCoordinates(formal_to_caller, context)).frame(untouched.items, context);
    }

    /// Rename a relation under a mapping whose range and separation
    /// have been checked by its caller. Frame cells are handled separately.
    pub fn renameCoordinates(self: Relation, formal_to_caller: []const Slot, context: *Context) !Relation {
        const allocator = context.allocator;
        var renaming: Renaming = .{ .context = context, .mapping = formal_to_caller, .phased = true };
        defer renaming.memo.deinit(allocator);
        return .{
            .returns = try renaming.apply(self.returns),
            .violates = try renaming.apply(self.violates),
        };
    }

    pub fn join(a: Relation, b: Relation, context: *Context) !Relation {
        return .{
            .returns = try context.select(a.returns, .yes, b.returns),
            .violates = try context.select(a.violates, .yes, b.violates),
        };
    }

    pub fn then(first: Relation, second: Relation, context: *Context) !Relation {
        var product: RelationalProduct = .{ .context = context };
        context.relation_scratch.clearRetainingCapacity();
        defer context.relation_scratch.clearRetainingCapacity();
        return .{
            .returns = try product.apply(first.returns, second.returns),
            .violates = try context.select(first.violates, .yes, try product.apply(first.returns, second.violates)),
        };
    }

    const RelationalProduct = struct {
        context: *Context,

        fn renamed(node: ?Node, from: Phase) ?Node {
            var value = node orelse return null;
            const index = @intFromEnum(value.slot);
            if (index % 3 == @intFromEnum(from))
                value.slot = coordinate(@enumFromInt(index / 3), .intermediate);
            return value;
        }

        // Conjoin while renaming and quantifying shared intermediate
        // coordinates. Avoid interning either renamed input or the product
        // before elimination.
        fn apply(self: *RelationalProduct, first: Formula, second: Formula) error{OutOfMemory}!Formula {
            if (first == .no or second == .no) return .no;
            if (first == .yes and second == .yes) return .yes;
            const key: RelationPair = .{ .first = first, .second = second };
            if (self.context.relation_scratch.get(key)) |existing| return existing;

            const left = renamed(self.context.node(first), .output);
            const right = renamed(self.context.node(second), .input);
            const slot = if (left == null) right.?.slot else if (right == null) left.?.slot else @as(Slot, @enumFromInt(@min(@intFromEnum(left.?.slot), @intFromEnum(right.?.slot))));
            const split_left = left != null and left.?.slot == slot;
            const split_right = right != null and right.?.slot == slot;
            const low = try self.apply(if (split_left) left.?.low else first, if (split_right) right.?.low else second);
            const high = try self.apply(if (split_left) left.?.high else first, if (split_right) right.?.high else second);
            const result = if (@intFromEnum(slot) % 3 == @intFromEnum(Phase.intermediate))
                try self.context.select(low, .yes, high)
            else
                try self.context.intern(.{ .slot = slot, .low = low, .high = high });
            try self.context.relation_scratch.put(self.context.allocator, key, result);
            return result;
        }
    };

    /// Add identity constraints for additional, disjoint coordinates.
    pub fn frame(self: Relation, slots: []const Slot, context: *Context) !Relation {
        const identity = try fromTransformer(.{}, slots, context);
        return .{ .returns = try context.select(self.returns, identity.returns, .no), .violates = self.violates };
    }

    /// Collect the logical coordinates used by an entry predicate.
    pub fn entrySupport(root: Formula, context: *const Context, allocator: std.mem.Allocator) ![]Slot {
        var seen: std.AutoHashMapUnmanaged(Formula, void) = .empty;
        defer seen.deinit(allocator);
        var coordinates: std.AutoHashMapUnmanaged(Slot, void) = .empty;
        defer coordinates.deinit(allocator);
        var pending: std.ArrayList(Formula) = .empty;
        defer pending.deinit(allocator);
        try pending.append(allocator, root);
        while (pending.pop()) |formula| {
            const node = context.node(formula) orelse continue;
            if ((try seen.getOrPut(allocator, formula)).found_existing) continue;
            const index = @intFromEnum(node.slot);
            if (index % 3 != @intFromEnum(Phase.input)) return error.InvalidEntryPredicate;
            try coordinates.put(allocator, @enumFromInt(index / 3), {});
            try pending.appendSlice(allocator, &.{ node.low, node.high });
        }
        const slots = try allocator.alloc(Slot, coordinates.count());
        var keys = coordinates.keyIterator();
        for (slots) |*slot| slot.* = keys.next().?.*;
        std.mem.sortUnstable(Slot, slots, {}, struct {
            fn lessThan(_: void, a: Slot, b: Slot) bool {
                return @intFromEnum(a) < @intFromEnum(b);
            }
        }.lessThan);
        return slots;
    }

    /// A fresh result coordinate may not read the caller's overwritten value.
    pub fn readsEntry(self: Relation, slot: Slot, context: *const Context, allocator: std.mem.Allocator) !bool {
        const target = coordinate(slot, .input);
        var seen: std.AutoHashMapUnmanaged(Formula, void) = .empty;
        defer seen.deinit(allocator);
        var pending: std.ArrayList(Formula) = .empty;
        defer pending.deinit(allocator);
        try pending.appendSlice(allocator, &.{ self.returns, self.violates });
        while (pending.pop()) |formula| {
            const node = context.node(formula) orelse continue;
            if (node.slot == target) return true;
            if (@intFromEnum(node.slot) > @intFromEnum(target)) continue;
            if ((try seen.getOrPut(allocator, formula)).found_existing) continue;
            try pending.appendSlice(allocator, &.{ node.low, node.high });
        }
        return false;
    }

    pub fn reachableNodeCount(self: Relation, context: *const Context, allocator: std.mem.Allocator) !usize {
        var seen: std.AutoHashMapUnmanaged(Formula, void) = .empty;
        defer seen.deinit(allocator);
        var pending: std.ArrayList(Formula) = .empty;
        defer pending.deinit(allocator);
        try pending.appendSlice(allocator, &.{ self.returns, self.violates });
        while (pending.pop()) |formula| {
            const node = context.node(formula) orelse continue;
            if ((try seen.getOrPut(allocator, formula)).found_existing) continue;
            try pending.appendSlice(allocator, &.{ node.low, node.high });
        }
        return seen.count();
    }

    pub fn returnDomain(self: Relation, context: *Context) !Formula {
        return rewrite(context, self.returns, .exists_output);
    }

    /// Hide a callee-local suffix of the frame. Existential projection
    /// preserves both possible returns and possible violations.
    pub fn hideLocals(self: Relation, first_local: usize, context: *Context) !Relation {
        const action: Rewrite = .{ .hide_locals = first_local };
        return .{
            .returns = try rewrite(context, self.returns, action),
            .violates = try rewrite(context, self.violates, action),
        };
    }

    /// Quantify hidden cells while compacting retained, ordered coordinates.
    pub fn projectCoordinates(self: Relation, mapping: []const ?Slot, context: *Context) !Relation {
        const action: Rewrite = .{ .project = mapping };
        return .{
            .returns = try rewrite(context, self.returns, action),
            .violates = try rewrite(context, self.violates, action),
        };
    }

    const Rewrite = union(enum) { lift_input, exists_output, hide_locals: usize, project: []const ?Slot };

    fn rewrite(context: *Context, formula: Formula, action: Rewrite) !Formula {
        var memo: std.AutoHashMapUnmanaged(Formula, Formula) = .empty;
        defer memo.deinit(context.allocator);
        return rewriteCached(context, formula, action, &memo);
    }

    fn rewriteCached(context: *Context, formula: Formula, action: Rewrite, memo: *std.AutoHashMapUnmanaged(Formula, Formula)) error{OutOfMemory}!Formula {
        const node = context.node(formula) orelse return formula;
        if (memo.get(formula)) |cached| return cached;
        const low = try rewriteCached(context, node.low, action, memo);
        const high = try rewriteCached(context, node.high, action, memo);
        const index = @intFromEnum(node.slot);
        const hidden = switch (action) {
            .lift_input => false,
            .exists_output => index % 3 == 2,
            .hide_locals => |boundary| index / 3 >= boundary,
            .project => |mapping| mapping[index / 3] == null,
        };
        const result = if (hidden)
            try context.select(low, .yes, high)
        else blk: {
            const mapped: Slot = switch (action) {
                .lift_input => coordinate(node.slot, .input),
                .exists_output, .hide_locals => node.slot,
                .project => |mapping| coordinate(mapping[index / 3].?, decodeCoordinate(node.slot).phase),
            };
            break :blk try context.select(try context.variable(mapped), high, low);
        };
        try memo.put(context.allocator, formula, result);
        return result;
    }
};

/// Contract approximation for erased dispatch over a shared relation footprint.
/// The precondition is a predicate over entry coordinates only. Divergence is
/// permitted. Access footprints and termination promises require separate facts.
pub const Contract = struct {
    accepts: Formula = .yes,
    outcomes: Formula,

    pub const Failure = enum { stronger_requirement, unexpected_return };

    pub fn check(self: Contract, implementation: Relation, context: *Context) !?Failure {
        if (try context.select(self.accepts, implementation.violates, .no) != .no)
            return .stronger_requirement;
        const permitted_returns = try context.select(self.accepts, implementation.returns, .no);
        const outside_contract = try context.select(self.outcomes, .no, permitted_returns);
        if (outside_contract != .no) return .unexpected_return;
        return null;
    }

    /// The caller proves the contract precondition and may observe any
    /// promised return. A rejection is an obligation even if no body returns.
    pub fn call(self: Contract, context: *Context) !Relation {
        return .{
            .returns = try context.select(self.accepts, self.outcomes, .no),
            .violates = try context.select(self.accepts, .no, .yes),
        };
    }
};

test "safety decision contracts retain custody correlated with the return tag" {
    var context: Context = .{ .allocator = std.testing.allocator };
    defer context.deinit();
    const resident: Slot = @enumFromInt(0);
    const success: Slot = @enumFromInt(1);
    const footprint: []const Slot = &.{ resident, success };
    const established = try Relation.fromTransformer(.{ .writes = &.{
        .{ .slot = resident, .value = .yes },
        .{ .slot = success, .value = .yes },
    } }, footprint, &context);
    const unchanged = try Relation.fromTransformer(.{ .writes = &.{
        .{ .slot = success, .value = .no },
    } }, footprint, &context);
    const body = try established.join(unchanged, &context);
    const entry_live = try context.variable(Relation.coordinate(resident, .input));
    const contract: Contract = .{
        .accepts = try context.select(entry_live, .no, .yes),
        .outcomes = body.returns,
    };
    try std.testing.expectEqual(null, try contract.check(body, &context));
    const wrong_error = try Relation.fromTransformer(.{ .writes = &.{
        .{ .slot = resident, .value = .yes },
        .{ .slot = success, .value = .no },
    } }, footprint, &context);
    try std.testing.expectEqual(Contract.Failure.unexpected_return, (try contract.check(wrong_error, &context)).?);

    const tag = try context.variable(success);
    const has_resident = try context.variable(resident);
    const missing_resident = try context.select(has_resident, .no, .yes);
    const observe_success = try Relation.fromTransformer(.{
        .returns = try context.select(tag, has_resident, .no),
        .violates = try context.select(tag, missing_resident, .no),
    }, footprint, &context);
    const observe_unconditionally = try Relation.fromTransformer(.{
        .returns = has_resident,
        .violates = missing_resident,
    }, footprint, &context);
    const call = try contract.call(&context);
    const guarded = try call.then(observe_success, &context);
    const unguarded = try call.then(observe_unconditionally, &context);
    try std.testing.expectEqual(.no, try context.select(contract.accepts, guarded.violates, .no));
    try std.testing.expectEqual(contract.accepts, try context.select(contract.accepts, unguarded.violates, .no));
}

test "safety custody transfer checks exact ownership and authority across all entries" {
    var context: Context = .{ .allocator = std.testing.allocator };
    defer context.deinit();
    const source: Slot = @enumFromInt(1);
    const destination: Slot = @enumFromInt(0);
    const permission: Slot = @enumFromInt(2);
    const footprint: []const Slot = &.{ destination, source, permission };
    const authority = try context.variable(permission);
    const transfer = try Relation.moveCustody(source, destination, authority, footprint, &context);
    try std.testing.expectError(error.UnprovedSeparation, Relation.moveCustody(source, source, authority, footprint, &context));

    const Values = struct {
        entry: u3,
        exit: u3,
        pub fn read(self: @This(), slot: Slot) bool {
            const coordinate = Relation.decodeCoordinate(slot);
            const value = if (coordinate.phase == .output) self.exit else self.entry;
            return value & (@as(u3, 1) << @as(u2, @intCast(@intFromEnum(coordinate.slot)))) != 0;
        }
    };
    for (0..8) |raw| {
        const entry: u3 = @intCast(raw);
        const accepted = entry == 6;
        try std.testing.expectEqual(!accepted, context.evaluate(transfer.violates, Values{ .entry = entry, .exit = 0 }));
        for (0..8) |exit| {
            try std.testing.expectEqual(accepted and exit == 5, context.evaluate(transfer.returns, Values{
                .entry = entry,
                .exit = @intCast(exit),
            }));
        }
    }

    const contract: Contract = .{ .accepts = try transfer.returnDomain(&context), .outcomes = transfer.returns };
    try std.testing.expectEqual(null, try contract.check(transfer, &context));
    const repeated = try transfer.then(transfer, &context);
    try std.testing.expectEqual(Contract.Failure.stronger_requirement, (try contract.check(repeated, &context)).?);
    const copy_instead = try Relation.fromTransformer(.{ .writes = &.{.{
        .slot = destination,
        .value = .yes,
    }} }, footprint, &context);
    try std.testing.expectEqual(Contract.Failure.unexpected_return, (try contract.check(copy_instead, &context)).?);
}

test "safety opaque transfers retain dependencies that block later relocation" {
    var context: Context = .{ .allocator = std.testing.allocator };
    defer context.deinit();
    const local: Slot = @enumFromInt(0);
    const occupied: Slot = @enumFromInt(1);
    const value_dependency: Slot = @enumFromInt(2);
    const domain_dependency: Slot = @enumFromInt(3);
    const footprint: []const Slot = &.{ local, occupied, value_dependency, domain_dependency };
    const custody = try Relation.moveCustody(local, occupied, .yes, footprint, &context);
    const retain = try Relation.retainDependencies(&.{.{ .value = value_dependency, .domain = domain_dependency }}, footprint, &context);
    const insert = try custody.then(retain, &context);

    const blocked = try context.variable(domain_dependency);
    const relocate = try Relation.moveCustody(occupied, local, try context.select(blocked, .no, .yes), footprint, &context);
    const composed = try insert.then(relocate, &context);
    const Values = struct {
        bits: u4,
        pub fn read(self: @This(), coordinate_id: Slot) bool {
            const slot = Relation.decodeCoordinate(coordinate_id).slot;
            return self.bits & (@as(u4, 1) << @as(u2, @intCast(@intFromEnum(slot)))) != 0;
        }
    };
    const returns = try composed.returnDomain(&context);
    for (0..16) |raw| {
        const bits: u4 = @intCast(raw);
        const succeeds = bits == 1;
        try std.testing.expectEqual(succeeds, context.evaluate(returns, Values{ .bits = bits }));
        try std.testing.expectEqual(!succeeds, context.evaluate(composed.violates, Values{ .bits = bits }));
    }

    // Even a body that faithfully transfers custody fails this contract
    // if it omits the dependency contribution.
    const contract: Contract = .{ .accepts = try insert.returnDomain(&context), .outcomes = insert.returns };
    try std.testing.expectEqual(null, try contract.check(insert, &context));
    try std.testing.expectEqual(Contract.Failure.unexpected_return, (try contract.check(custody, &context)).?);
}
