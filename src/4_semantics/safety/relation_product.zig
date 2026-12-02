//! Factorized safe returns and a separate predicate on entry violations.
//! All effects must explicitly declare their exact read and write footprint.
const std = @import("std");
const decision = @import("decision_transformer.zig");
const Slot = @import("decision_transformer.zig").Slot;

pub const Factor = struct {
    /// Sorted unique coordinates, covering every read and write.
    footprint: []const Slot,
    relation: decision.Relation,
};

pub const Product = struct {
    const StoredFactor = struct {
        footprint: []const Slot,
        relation: decision.Relation,
        return_domain: decision.Formula,
    };

    factors: std.ArrayList(StoredFactor) = .empty,
    violates: decision.Formula = .no,

    /// Turn a simultaneous update into a factor over its actual support.
    /// Failure predicates remain separate so they do not connect normal
    /// return factors through cells used only on a failing path.
    pub fn fromTransformer(effect: decision.Transformer, context: *decision.Context, arena: std.mem.Allocator) !Product {
        const allocator = context.allocator;
        var cells: std.AutoHashMapUnmanaged(Slot, void) = .empty;
        defer cells.deinit(allocator);
        var visited: std.AutoHashMapUnmanaged(decision.Formula, void) = .empty;
        defer visited.deinit(allocator);
        var pending: std.ArrayList(decision.Formula) = .empty;
        defer pending.deinit(allocator);
        try pending.append(allocator, effect.returns);
        for (effect.writes) |write| {
            try cells.put(allocator, write.slot, {});
            try pending.append(allocator, write.value);
        }
        while (pending.pop()) |formula| {
            const node = context.node(formula) orelse continue;
            if ((try visited.getOrPut(allocator, formula)).found_existing) continue;
            try cells.put(allocator, node.slot, {});
            try pending.appendSlice(allocator, &.{ node.low, node.high });
        }
        const scope = try arena.alloc(Slot, cells.count());
        var keys = cells.keyIterator();
        for (scope) |*slot| slot.* = keys.next().?.*;
        std.mem.sortUnstable(Slot, scope, {}, struct {
            fn lessThan(_: void, left: Slot, right: Slot) bool {
                return @intFromEnum(left) < @intFromEnum(right);
            }
        }.lessThan);
        return fromRelation(try decision.Relation.fromTransformer(effect, scope, context), scope, context, arena);
    }

    pub fn fromRelation(relation: decision.Relation, scope: []const Slot, context: *decision.Context, arena: std.mem.Allocator) !Product {
        var product: Product = .{ .violates = relation.violates };
        if (scope.len != 0 or relation.returns != .yes) {
            try product.append(.{ .footprint = scope, .relation = .{ .returns = relation.returns } }, context, arena);
        }
        return product;
    }

    pub const ProvenanceMove = struct {
        source: Slot,
        destination: Slot,
    };

    pub const AuthorizationTarget = struct {
        selected: decision.Formula,
        available: Slot,
    };

    /// A copied address retains a selector, while availability belongs to
    /// the authorization itself. All aliases must name the same cell.
    /// Each admitted state must select exactly one represented identity.
    pub fn useAuthorization(
        targets: []const AuthorizationTarget,
        mode: enum { check, consume },
        context: *decision.Context,
        arena: std.mem.Allocator,
    ) !Product {
        const scratch = context.allocator;
        const writes = try scratch.alloc(decision.Write, if (mode == .consume) targets.len else 0);
        defer scratch.free(writes);
        var selected: decision.Formula = .no;
        var valid: decision.Formula = .yes;
        for (targets, 0..) |target, index| {
            const available = try context.variable(target.available);
            const unique_and_available = try context.select(selected, .no, available);
            valid = try context.select(target.selected, try context.select(unique_and_available, valid, .no), valid);
            selected = try context.select(target.selected, .yes, selected);
            if (mode == .consume) writes[index] = .{
                .slot = target.available,
                .value = try context.select(target.selected, .no, available),
            };
        }
        std.mem.sortUnstable(decision.Write, writes, {}, struct {
            fn lessThan(_: void, left: decision.Write, right: decision.Write) bool {
                return @intFromEnum(left.slot) < @intFromEnum(right.slot);
            }
        }.lessThan);
        for (writes, 0..) |write, index| {
            if (index != 0 and writes[index - 1].slot == write.slot) return error.UnprovedSeparation;
        }
        const ready = try context.select(selected, valid, .no);
        return fromTransformer(.{
            .returns = ready,
            .violates = try context.select(ready, .no, .yes),
            .writes = writes,
        }, context, arena);
    }

    pub const RangeMembership = struct {
        source: Slot,
        destination: Slot,
    };

    /// Each pair describes possible membership in the same partition cell.
    /// The caller must supply a complete partition of both represented ranges.
    /// An empty membership set denotes missing evidence.
    pub fn separatedRanges(partition: []const RangeMembership, context: *decision.Context) !decision.Formula {
        var source_known: decision.Formula = .no;
        var destination_known: decision.Formula = .no;
        var disjoint: decision.Formula = .yes;
        for (partition) |cell| {
            const source = try context.variable(cell.source);
            const destination = try context.variable(cell.destination);
            source_known = try context.select(source, .yes, source_known);
            destination_known = try context.select(destination, .yes, destination_known);
            const shared = try context.select(source, destination, .no);
            disjoint = try context.select(shared, .no, disjoint);
        }
        return context.select(source_known, try context.select(destination_known, disjoint, .no), .no);
    }

    /// Transfer provenance alongside custody. Corresponding coordinates
    /// describe membership in the same origin class at both places.
    /// Occupancy and access must be proved independently of provenance.
    pub fn moveCustody(
        source: Slot,
        destination: Slot,
        authority: decision.Formula,
        provenance: []const ProvenanceMove,
        context: *decision.Context,
        arena: std.mem.Allocator,
    ) !Product {
        var custody: [2]decision.Write = undefined;
        var permitted = authority;
        for (provenance) |origin| {
            permitted = try context.select(try context.variable(origin.destination), .no, permitted);
        }
        var effect = try decision.Relation.custodyMoveEffect(source, destination, permitted, &custody, context);
        if (provenance.len == 0) return fromTransformer(effect, context, arena);

        const scratch = context.allocator;
        const writes = try scratch.alloc(decision.Write, try std.math.add(usize, custody.len, try std.math.mul(usize, provenance.len, 2)));
        defer scratch.free(writes);
        @memcpy(writes[0..custody.len], &custody);
        for (provenance, 0..) |origin, index| {
            const offset = custody.len + index * 2;
            writes[offset] = .{ .slot = origin.source, .value = .no };
            writes[offset + 1] = .{ .slot = origin.destination, .value = try context.variable(origin.source) };
        }
        std.mem.sortUnstable(decision.Write, writes, {}, struct {
            fn lessThan(_: void, left: decision.Write, right: decision.Write) bool {
                return @intFromEnum(left.slot) < @intFromEnum(right.slot);
            }
        }.lessThan);
        for (writes[1..], writes[0 .. writes.len - 1]) |right, left| {
            if (left.slot == right.slot) return error.UnprovedSeparation;
        }
        effect.writes = writes;
        return fromTransformer(effect, context, arena);
    }

    /// Forget the post-values of a bounded write footprint. Each cell can
    /// change independently. Callers must establish the footprint and its
    /// access obligations before using this as a normal-return effect.
    /// The result borrows the footprint slice.
    pub fn forgetWrites(scope: []const Slot, context: *decision.Context, arena: std.mem.Allocator) !Product {
        var result: Product = .{};
        for (scope) |*cell| {
            try result.append(.{ .footprint = cell[0..1], .relation = .{ .returns = .yes } }, context, arena);
        }
        return result;
    }

    /// Build each connected dependency component once. Contributions
    /// remain simultaneous even when a destination is also a source.
    pub fn retention(dependencies: []const decision.Relation.Dependency, context: *decision.Context, arena: std.mem.Allocator) !Product {
        const scratch = context.allocator;
        const parents = try scratch.alloc(usize, dependencies.len);
        defer scratch.free(parents);
        var by_slot: std.AutoHashMapUnmanaged(Slot, usize) = .empty;
        defer by_slot.deinit(scratch);
        for (dependencies, 0..) |dependency, index| {
            parents[index] = index;
            for ([_]Slot{ dependency.value, dependency.domain }) |slot| {
                const entry = try by_slot.getOrPut(scratch, slot);
                if (entry.found_existing) {
                    const existing = componentRoot(parents, entry.value_ptr.*);
                    const current = componentRoot(parents, index);
                    parents[@max(existing, current)] = @min(existing, current);
                } else entry.value_ptr.* = index;
            }
        }

        const Member = struct {
            root: usize,
            index: usize,
            fn lessThan(_: void, left: @This(), right: @This()) bool {
                return left.root < right.root;
            }
        };
        const members = try scratch.alloc(Member, dependencies.len);
        defer scratch.free(members);
        for (members, 0..) |*member, index| member.* = .{ .root = componentRoot(parents, index), .index = index };
        std.mem.sortUnstable(Member, members, {}, Member.lessThan);

        var result: Product = .{};
        var group: std.ArrayList(decision.Relation.Dependency) = .empty;
        defer group.deinit(scratch);
        var slots: std.ArrayList(Slot) = .empty;
        defer slots.deinit(scratch);
        var start: usize = 0;
        while (start < members.len) {
            group.clearRetainingCapacity();
            slots.clearRetainingCapacity();
            var end = start;
            while (end < members.len and members[end].root == members[start].root) : (end += 1) {
                const dependency = dependencies[members[end].index];
                try group.append(scratch, dependency);
                try slots.appendSlice(scratch, &.{ dependency.value, dependency.domain });
            }
            std.mem.sortUnstable(Slot, slots.items, {}, struct {
                fn lessThan(_: void, left: Slot, right: Slot) bool {
                    return @intFromEnum(left) < @intFromEnum(right);
                }
            }.lessThan);
            var unique: usize = 0;
            for (slots.items) |slot| {
                if (unique != 0 and slots.items[unique - 1] == slot) continue;
                slots.items[unique] = slot;
                unique += 1;
            }
            const scope = try arena.dupe(Slot, slots.items[0..unique]);
            const effect = try decision.Relation.retainDependencies(group.items, scope, context);
            try result.factors.append(arena, .{ .footprint = scope, .relation = effect, .return_domain = .yes });
            start = end;
        }
        return result;
    }

    fn componentRoot(parents: []usize, index: usize) usize {
        var current = index;
        while (parents[current] != current) {
            parents[current] = parents[parents[current]];
            current = parents[current];
        }
        return current;
    }

    /// Footprints stored in the product belong to the caller's arena.
    pub fn append(self: *Product, incoming: Factor, context: *decision.Context, arena: std.mem.Allocator) !void {
        var affected: std.ArrayList(usize) = .empty;
        defer affected.deinit(context.allocator);
        var merged_scope: []const Slot = incoming.footprint;
        var previous_scope: []const Slot = &.{};
        var previous: decision.Relation = .{ .returns = .yes };
        for (self.factors.items, 0..) |factor, index| {
            // Existing factors are mutually disjoint. Only the incoming
            // footprint can connect two of them.
            if (!overlap(factor.footprint, incoming.footprint)) continue;
            try affected.append(context.allocator, index);
            merged_scope = try merge(arena, merged_scope, factor.footprint, .union_set);
            previous_scope = try merge(arena, previous_scope, factor.footprint, .union_set);
            previous.returns = try context.select(previous.returns, factor.relation.returns, .no);
        }
        var updated = if (affected.items.len == 0) incoming.relation else blk: {
            previous = try previous.frame(try merge(arena, merged_scope, previous_scope, .difference), context);
            const next = try incoming.relation.frame(try merge(arena, merged_scope, incoming.footprint, .difference), context);
            break :blk try previous.then(next, context);
        };
        // A newly found violation is reachable only if all unrelated
        // prefix factors have at least one returning outcome. Their
        // footprints are independent, so existential projection commutes
        // with conjunction here. Previous violations remain observable.
        var new_violation = updated.violates;
        if (new_violation != .no) {
            var affected_index: usize = 0;
            for (self.factors.items, 0..) |factor, index| {
                if (affected_index < affected.items.len and affected.items[affected_index] == index) {
                    affected_index += 1;
                    continue;
                }
                new_violation = try context.select(factor.return_domain, new_violation, .no);
                if (new_violation == .no) break;
            }
        }
        const violations = try context.select(self.violates, .yes, new_violation);
        const domain = try updated.returnDomain(context);
        updated.violates = .no;
        try self.factors.ensureUnusedCapacity(arena, 1);
        var end = affected.items.len;
        while (end != 0) {
            end -= 1;
            _ = self.factors.swapRemove(affected.items[end]);
        }
        self.factors.appendAssumeCapacity(.{ .footprint = merged_scope, .relation = updated, .return_domain = domain });
        self.violates = violations;
    }

    /// Compose two reduced summaries without materializing their return
    /// products. The second violation observes the first return state even
    /// if the second summary also has safe outcomes on that same entry.
    /// Both operands use the same frame and decision context. The result
    /// borrows their footprint slices and owns its factor list in arena.
    pub fn then(first: Product, second: Product, context: *decision.Context, arena: std.mem.Allocator) !Product {
        if (!first.hasNormalReturn())
            return fromRelation(.{ .violates = first.violates }, &.{}, context, arena);
        const violations = try first.violationsThrough(second.violates, context);
        if (!second.hasNormalReturn())
            return fromRelation(.{ .violates = violations }, &.{}, context, arena);
        var result: Product = .{ .violates = violations };
        try result.factors.appendSlice(arena, first.factors.items);
        for (second.factors.items) |factor| {
            try result.append(.{ .footprint = factor.footprint, .relation = factor.relation }, context, arena);
        }
        return result;
    }

    fn violationsThrough(first: Product, next_violation: decision.Formula, context: *decision.Context) !decision.Formula {
        if (next_violation == .no or first.violates == .yes) return first.violates;
        const scratch = context.allocator;
        const support = try decision.Relation.entrySupport(next_violation, context, scratch);
        defer scratch.free(support);
        var selected_scope: []const Slot = &.{};
        defer scratch.free(selected_scope);
        var prefix: decision.Relation = .{ .returns = .yes };
        var unrelated_domain: decision.Formula = .yes;
        for (first.factors.items) |factor| {
            if (overlap(support, factor.footprint)) {
                const expanded = try merge(scratch, selected_scope, factor.footprint, .union_set);
                scratch.free(selected_scope);
                selected_scope = expanded;
                prefix.returns = try context.select(prefix.returns, factor.relation.returns, .no);
            } else {
                unrelated_domain = try context.select(unrelated_domain, factor.return_domain, .no);
            }
        }
        const untouched = try merge(scratch, support, selected_scope, .difference);
        defer scratch.free(untouched);
        prefix = try prefix.frame(untouched, context);
        const pulled = try prefix.then(.{ .violates = next_violation }, context);
        const reachable = try context.select(unrelated_domain, pulled.violates, .no);
        return context.select(first.violates, .yes, reachable);
    }

    /// Exact union of normal outcomes, retaining identical conjuncts.
    /// The changing factors must be joined together because the choice
    /// of predecessor can correlate otherwise disjoint coordinates.
    pub fn join(first: Product, second: Product, context: *decision.Context, arena: std.mem.Allocator) !Product {
        const violations = try context.select(first.violates, .yes, second.violates);
        // A branch without a normal outcome contributes only its failures.
        // Its coordinates cannot correlate the surviving branch's factors.
        if (!first.hasNormalReturn() or !second.hasNormalReturn()) {
            const surviving = if (first.hasNormalReturn()) first else second;
            if (!surviving.hasNormalReturn())
                return fromRelation(.{ .violates = violations }, &.{}, context, arena);
            return .{ .factors = try surviving.factors.clone(arena), .violates = violations };
        }
        const scratch = context.allocator;
        const matched = try scratch.alloc(bool, second.factors.items.len);
        defer scratch.free(matched);
        @memset(matched, false);
        var result: Product = .{ .violates = violations };
        var left: Product = .{};
        defer left.factors.deinit(scratch);
        var right: Product = .{};
        defer right.factors.deinit(scratch);
        for (first.factors.items) |factor| {
            for (second.factors.items, matched) |other, *used| {
                if (used.* or !std.meta.eql(factor.relation, other.relation) or
                    !std.mem.eql(Slot, factor.footprint, other.footprint)) continue;
                used.* = true;
                try result.factors.append(arena, factor);
                break;
            } else try left.factors.append(scratch, factor);
        }
        for (second.factors.items, matched) |factor, used| {
            if (!used) try right.factors.append(scratch, factor);
        }
        if (left.factors.items.len == 0 and right.factors.items.len == 0) return result;

        var scope: []const Slot = &.{};
        defer scratch.free(scope);
        for ([_]Product{ left, right }) |remainder| {
            for (remainder.factors.items) |factor| {
                const expanded = try merge(scratch, scope, factor.footprint, .union_set);
                scratch.free(scope);
                scope = expanded;
            }
        }
        var temporary = std.heap.ArenaAllocator.init(scratch);
        defer temporary.deinit();
        const left_relation = try left.materialize(scope, context, temporary.allocator());
        const right_relation = try right.materialize(scope, context, temporary.allocator());
        const union_relation = try left_relation.join(right_relation, context);
        try result.factors.append(arena, .{
            .footprint = try arena.dupe(Slot, scope),
            .relation = union_relation,
            .return_domain = try union_relation.returnDomain(context),
        });
        return result;
    }

    /// Disjoint factors can eliminate their outputs independently.
    /// Implicit identity outside their footprints admits every entry.
    pub fn returnDomain(self: Product, context: *decision.Context) !decision.Formula {
        var domain: decision.Formula = .yes;
        for (self.factors.items) |factor| {
            domain = try context.select(factor.return_domain, domain, .no);
            if (domain == .no) break;
        }
        return domain;
    }

    pub fn isBottom(self: Product) bool {
        return self.violates == .no and !self.hasNormalReturn();
    }

    pub fn hasNormalReturn(self: Product) bool {
        for (self.factors.items) |factor| {
            if (factor.return_domain == .no) return false;
        }
        return true;
    }

    /// Select an effect using the entry predicate, preserving both
    /// branch-dependent returns and violations.
    pub fn branch(
        predicate: decision.Formula,
        yes: Product,
        no: Product,
        context: *decision.Context,
        arena: std.mem.Allocator,
    ) !Product {
        const taken = try entryFilter(predicate, context, arena);
        const skipped = try entryFilter(try context.select(predicate, .no, .yes), context, arena);
        return (try taken.then(yes, context, arena)).join(try skipped.then(no, context, arena), context, arena);
    }

    /// Select normal exits by a predicate on the returned state. Earlier
    /// violations remain observable even if they produce no selected exit.
    pub fn selectOutcome(self: Product, predicate: decision.Formula, context: *decision.Context, arena: std.mem.Allocator) !Product {
        return self.then(try entryFilter(predicate, context, arena), context, arena);
    }

    /// Prove safety on the admitted entries and a predicate on every
    /// normal exit. Both predicates use the same input-coordinate
    /// convention. Composition pulls the exit check back through the
    /// body without materializing its return relation.
    pub fn establishes(self: Product, pre: decision.Formula, post: decision.Formula, context: *decision.Context) !bool {
        if (pre == .no) return true;
        if (try context.select(pre, self.violates, .no) != .no) return false;
        const failed_post = try context.select(post, .no, .yes);
        const violations = try self.violationsThrough(failed_post, context);
        return (try context.select(pre, violations, .no)) == .no;
    }

    pub const ContractFailure = enum { stronger_requirement, unexpected_return };

    /// Verify a contract only on admitted entries. Both the body and
    /// promised outcomes are in the same frame, with implicit identity
    /// on cells outside their factors.
    pub fn checkContract(
        self: Product,
        accepts: decision.Formula,
        outcomes: Product,
        context: *decision.Context,
    ) !?ContractFailure {
        if (try context.select(accepts, self.violates, .no) != .no)
            return .stronger_requirement;
        if (accepts == .no or !self.hasNormalReturn()) return null;

        var work = std.heap.ArenaAllocator.init(context.allocator);
        defer work.deinit();
        const arena = work.allocator();
        const admission = try entryFilter(accepts, context, arena);
        var implementation = self;
        implementation.violates = .no;
        const admitted = try admission.then(implementation, context, arena);
        if (!try outcomes.covers(admitted, context)) return .unexpected_return;
        return null;
    }

    /// Construct the call effect of a verified contract. Admission
    /// failures remain observable even where the contract has no return.
    pub fn publishContract(
        implementation: Product,
        accepts: decision.Formula,
        outcomes: Product,
        context: *decision.Context,
        arena: std.mem.Allocator,
    ) !Product {
        if (try implementation.checkContract(accepts, outcomes, context)) |failure| switch (failure) {
            .stronger_requirement => return error.ContractRequiresMoreThanDeclared,
            .unexpected_return => return error.ContractReturnsOutsideDeclaration,
        };
        const admission = try entryFilter(accepts, context, arena);
        var normal = outcomes;
        normal.violates = .no;
        var call = try admission.then(normal, context, arena);
        call.violates = try context.select(accepts, .no, .yes);
        return call;
    }

    fn entryFilter(accepts: decision.Formula, context: *decision.Context, arena: std.mem.Allocator) !Product {
        if (accepts == .yes) return .{};
        const scope = try decision.Relation.entrySupport(accepts, context, arena);
        const guard = try (decision.Relation{ .returns = accepts }).frame(scope, context);
        return fromRelation(guard, scope, context, arena);
    }

    /// Compare denotations, including differently partitioned products.
    /// A required factor only has to be checked against incoming factors
    /// sharing its cells. Other nonempty factors cannot affect implication.
    pub fn covers(self: Product, incoming: Product, context: *decision.Context) !bool {
        if (try context.select(self.violates, .no, incoming.violates) != .no) return false;
        if (!incoming.hasNormalReturn()) return true;
        if (!self.hasNormalReturn()) return false;
        // Formulas are interned in this context. Equal factors require no
        // framing, allocation or implication checks at a stable header.
        if (self.factors.items.len == incoming.factors.items.len) {
            for (self.factors.items, incoming.factors.items) |previous, next| {
                if (previous.relation.returns != next.relation.returns or
                    !std.mem.eql(Slot, previous.footprint, next.footprint)) break;
            } else return true;
        }
        const scratch = context.allocator;
        for (self.factors.items) |required| {
            var premise: decision.Relation = .{ .returns = .yes };
            var untouched: []const Slot = try scratch.dupe(Slot, required.footprint);
            defer scratch.free(untouched);
            for (incoming.factors.items) |factor| {
                if (!overlap(required.footprint, factor.footprint)) continue;
                const remaining = try merge(scratch, untouched, factor.footprint, .difference);
                scratch.free(untouched);
                untouched = remaining;
                premise.returns = try context.select(premise.returns, factor.relation.returns, .no);
            }
            premise = try premise.frame(untouched, context);
            if (!try required.relation.covers(premise, context)) return false;
        }

        // Cells outside the covering product are implicitly unchanged.
        for (incoming.factors.items) |factor| {
            var untouched: []const Slot = try scratch.dupe(Slot, factor.footprint);
            defer scratch.free(untouched);
            for (self.factors.items) |required| {
                if (!overlap(required.footprint, untouched)) continue;
                const remaining = try merge(scratch, untouched, required.footprint, .difference);
                scratch.free(untouched);
                untouched = remaining;
            }
            if (untouched.len == 0) continue;
            const identity = try (decision.Relation{ .returns = .yes }).frame(untouched, context);
            if (!try identity.covers(factor.relation, context)) return false;
        }
        return true;
    }

    /// Borrow an immutable product and a remapping of full logical frames.
    /// A relation over distinct cells requires an injective mapping.
    /// Scratch records which caller cells require an unchanged frame.
    pub fn bind(
        self: Product,
        context: *const decision.Context,
        formal_to_caller: []const Slot,
        mapped: []bool,
    ) !Bound {
        @memset(mapped, false);
        for (formal_to_caller) |slot| {
            const index = @intFromEnum(slot);
            if (index >= mapped.len) return error.MissingCoordinate;
            if (mapped[index]) return error.UnprovedSeparation;
            mapped[index] = true;
        }
        for (self.factors.items) |factor| {
            if (factor.footprint.len != 0 and @intFromEnum(factor.footprint[factor.footprint.len - 1]) >= formal_to_caller.len)
                return error.MissingCoordinate;
            // A formal cell outside the factors is also preserved. Leave
            // it unset so the same frame check covers both kinds of cells.
        }
        @memset(mapped, false);
        for (self.factors.items) |factor| for (factor.footprint) |slot| {
            mapped[@intFromEnum(formal_to_caller[@intFromEnum(slot)])] = true;
        };
        return .{ .product = self, .context = context, .mapping = formal_to_caller, .written_frame = mapped };
    }

    /// Rebase a product for further symbolic composition. Concrete
    /// application can instead borrow the mapping through bind.
    pub fn rebase(self: Product, mapping: []const Slot, caller_width: usize, context: *decision.Context, arena: std.mem.Allocator) !Product {
        const scratch = context.allocator;
        const mapped = try scratch.alloc(bool, caller_width);
        defer scratch.free(mapped);
        for (mapping) |slot| {
            if (@intFromEnum(slot) > (std.math.maxInt(u32) - 2) / 3) return error.InvalidFootprint;
        }
        _ = try self.bind(context, mapping, mapped);
        return self.rename(mapping, context, arena);
    }

    /// Rebase explicitly retained cells. A missing actual is permitted
    /// only for a formal outside the violation support whose normal
    /// behavior is an independent identity frame.
    pub fn rebaseSparse(self: Product, mapping: []const ?Slot, caller_width: usize, context: *decision.Context, arena: std.mem.Allocator) !Product {
        const scratch = context.allocator;
        const dense = try scratch.alloc(Slot, mapping.len);
        defer scratch.free(dense);
        const used = try scratch.alloc(bool, caller_width);
        defer scratch.free(used);
        @memset(used, false);
        for (mapping, dense) |actual, *slot| {
            slot.* = actual orelse @enumFromInt(0);
            if (actual == null) continue;
            const index = @intFromEnum(slot.*);
            if (index >= caller_width) return error.MissingCoordinate;
            if (index > (std.math.maxInt(u32) - 2) / 3) return error.InvalidFootprint;
            if (used[index]) return error.UnprovedSeparation;
            used[index] = true;
        }
        const failures = try decision.Relation.entrySupport(self.violates, context, scratch);
        defer scratch.free(failures);
        for (failures) |slot| {
            const index = @intFromEnum(slot);
            if (index >= mapping.len or mapping[index] == null) return error.MissingCoordinate;
        }

        const failure = try (decision.Relation{ .violates = self.violates }).renameCoordinates(dense, context);
        var result: Product = .{ .violates = failure.violates };
        try result.factors.ensureTotalCapacity(arena, self.factors.items.len);
        var projection: ?[]?Slot = null;
        defer if (projection) |slots| scratch.free(slots);
        var omitted: std.ArrayList(Slot) = .empty;
        defer omitted.deinit(scratch);
        var retained: std.ArrayList(Slot) = .empty;
        defer retained.deinit(scratch);
        for (self.factors.items) |factor| {
            omitted.clearRetainingCapacity();
            for (factor.footprint) |slot| {
                const index = @intFromEnum(slot);
                if (index >= mapping.len) return error.MissingCoordinate;
                if (mapping[index] == null) try omitted.append(scratch, slot);
            }
            if (omitted.items.len == 0) {
                try result.appendRenamedFactor(factor.footprint, factor.relation, dense, context, arena);
                continue;
            }
            if (projection == null) {
                const slots = try scratch.alloc(?Slot, mapping.len);
                for (mapping, slots, 0..) |actual, *slot, index|
                    slot.* = if (actual != null) @enumFromInt(index) else null;
                projection = slots;
            }
            const projected = try factor.relation.projectCoordinates(projection.?, context);
            const restored = try projected.frame(omitted.items, context);
            if (restored.returns != factor.relation.returns) return error.MissingCoordinate;
            retained.clearRetainingCapacity();
            for (factor.footprint) |slot| {
                if (mapping[@intFromEnum(slot)] != null) try retained.append(scratch, slot);
            }
            if (try isImplicitFrame(projected, retained.items, context)) continue;
            try result.appendRenamedFactor(retained.items, projected, dense, context, arena);
        }
        return result;
    }

    fn rename(self: Product, mapping: []const Slot, context: *decision.Context, arena: std.mem.Allocator) !Product {
        const failure = try (decision.Relation{ .violates = self.violates }).renameCoordinates(mapping, context);
        var result: Product = .{ .violates = failure.violates };
        try result.factors.ensureTotalCapacity(arena, self.factors.items.len);
        for (self.factors.items) |factor| {
            try result.appendRenamedFactor(factor.footprint, factor.relation, mapping, context, arena);
        }
        return result;
    }

    fn appendRenamedFactor(self: *Product, footprint: []const Slot, effect: decision.Relation, mapping: []const Slot, context: *decision.Context, arena: std.mem.Allocator) !void {
        const scope = try arena.alloc(Slot, footprint.len);
        for (footprint, scope) |formal, *actual| actual.* = mapping[@intFromEnum(formal)];
        std.mem.sortUnstable(Slot, scope, {}, struct {
            fn lessThan(_: void, left: Slot, right: Slot) bool {
                return @intFromEnum(left) < @intFromEnum(right);
            }
        }.lessThan);
        const relation = try effect.renameCoordinates(mapping, context);
        self.factors.appendAssumeCapacity(.{
            .footprint = scope,
            .relation = relation,
            .return_domain = try relation.returnDomain(context),
        });
    }

    /// Compose with a symbolic caller without constructing a complete
    /// callee relation. Call failures are evaluated on the original
    /// entry, independently of which factor has a normal return.
    pub fn applySymbolic(self: Product, prefix: decision.Relation, footprint: []const Slot, context: *decision.Context) !decision.Relation {
        const allocator = context.allocator;
        var result = prefix;
        const failed = try prefix.then(.{ .violates = self.violates }, context);
        for (self.factors.items) |factor| {
            const untouched = try merge(allocator, footprint, factor.footprint, .difference);
            defer allocator.free(untouched);
            const framed = try factor.relation.frame(untouched, context);
            result = try result.then(framed, context);
        }
        return result.join(failed, context);
    }

    /// Whether a cell occurs in any explicit normal factor or fault
    /// predicate. Implicit identity does not count as an access.
    pub fn referencesCell(self: Product, slot: Slot, context: *const decision.Context, allocator: std.mem.Allocator) !bool {
        for (self.factors.items) |factor| {
            if (std.mem.indexOfScalar(Slot, factor.footprint, slot) != null) return true;
        }
        return (decision.Relation{ .violates = self.violates }).readsEntry(slot, context, allocator);
    }

    /// A saved observation may be retired, but never renewed by a
    /// summary that received it from the caller.
    pub fn cannotRenewCell(self: Product, slot: Slot, context: *decision.Context) !bool {
        if (!self.hasNormalReturn()) return true;
        for (self.factors.items) |factor| {
            if (std.mem.indexOfScalar(Slot, factor.footprint, slot) == null) continue;
            const entry = try context.variable(decision.Relation.coordinate(slot, .input));
            const exit = try context.variable(decision.Relation.coordinate(slot, .output));
            const revived = try context.select(entry, .no, exit);
            return (try context.select(revived, factor.relation.returns, .no)) == .no;
        }
        return true;
    }

    pub fn frameCopiedOutputs(self: Product, copied: []const Slot, context: *decision.Context, arena: std.mem.Allocator) !Product {
        var result = self;
        var private: std.ArrayList(Slot) = .empty;
        defer private.deinit(context.allocator);
        for (self.factors.items, 0..) |factor, index| {
            private.clearRetainingCapacity();
            for (factor.footprint) |slot| {
                if (std.mem.indexOfScalar(Slot, copied, slot) == null) continue;
                try private.append(context.allocator, slot);
            }
            if (private.items.len == 0) continue;
            const relation = try factor.relation.frameCopiedOutputs(private.items, context);
            if (relation.returns == factor.relation.returns) continue;
            if (result.factors.items.ptr == self.factors.items.ptr)
                result.factors = try self.factors.clone(arena);
            result.factors.items[index].relation = relation;
            // Forgetting outputs leaves the normal-return domain intact.
        }
        return result;
    }

    /// Test a frame obligation without combining independent factors.
    pub fn preservesCell(self: Product, slot: Slot, context: *decision.Context) !bool {
        if (!self.hasNormalReturn()) return true;
        for (self.factors.items) |factor| {
            if (std.mem.indexOfScalar(Slot, factor.footprint, slot) == null) continue;
            const identity = try (decision.Relation{ .returns = .yes }).frame(&.{slot}, context);
            return (try context.select(identity.returns, .no, factor.relation.returns)) == .no;
        }
        return true;
    }

    pub fn readsEntry(self: Product, slot: Slot, context: *const decision.Context, allocator: std.mem.Allocator) !bool {
        if (try (decision.Relation{ .violates = self.violates }).readsEntry(slot, context, allocator)) return true;
        if (!self.hasNormalReturn()) return false;
        for (self.factors.items) |factor| {
            if (std.mem.indexOfScalar(Slot, factor.footprint, slot) != null)
                return factor.relation.readsEntry(slot, context, allocator);
        }
        return true; // An implicit frame preserves the previous value.
    }

    pub const Bound = struct {
        product: Product,
        context: *const decision.Context,
        mapping: []const Slot,
        written_frame: []const bool,

        fn Environment(comptime Input: type, comptime Output: type) type {
            return struct {
                mapping: []const Slot,
                entry: Input,
                exit: Output,

                pub fn read(self: @This(), encoded: Slot) bool {
                    const coordinate = decision.Relation.decodeCoordinate(encoded);
                    const caller = self.mapping[@intFromEnum(coordinate.slot)];
                    return switch (coordinate.phase) {
                        .input => self.entry.read(caller),
                        .output => if (Output == void) unreachable else self.exit.read(caller),
                        .intermediate => unreachable,
                    };
                }
            };
        }

        const Truth = decision.Context.Truth;

        pub const Outcome = struct {
            may_return: bool,
            may_violate: bool,
        };

        const PartialEnvironment = struct {
            mapping: []const Slot,
            entry: []const Truth,
            output_test: ?struct { slot: Slot, value: bool } = null,

            pub fn read(self: PartialEnvironment, encoded: Slot) ?bool {
                const coordinate = decision.Relation.decodeCoordinate(encoded);
                const caller = self.mapping[@intFromEnum(coordinate.slot)];
                return switch (coordinate.phase) {
                    .input => switch (self.entry[@intFromEnum(caller)]) {
                        .yes => true,
                        .no => false,
                        .either => null,
                    },
                    .output => if (self.output_test) |test_value|
                        if (test_value.slot == coordinate.slot) test_value.value else null
                    else
                        null,
                    .intermediate => unreachable,
                };
            }
        };

        /// Compute the best independent Boolean approximation of the
        /// returning states. Entry and exit buffers must be disjoint.
        /// Only read exit when may_return is true.
        pub fn apply(
            self: Bound,
            entry: []const Truth,
            exit: []Truth,
            scratch: *std.AutoHashMapUnmanaged(decision.Formula, Truth),
            allocator: std.mem.Allocator,
        ) !Outcome {
            if (entry.len != self.written_frame.len or exit.len != entry.len) return error.InvalidFrame;
            var environment: PartialEnvironment = .{ .mapping = self.mapping, .entry = entry };
            const violation = try self.context.evaluatePartial(self.product.violates, environment, scratch, allocator) != .no;
            // Factors have disjoint supports, including inputs. Each must
            // have an outcome for a global return to exist.
            for (self.product.factors.items) |factor| {
                if (try self.context.evaluatePartial(factor.relation.returns, environment, scratch, allocator) == .no)
                    return .{ .may_return = false, .may_violate = violation };
            }
            @memcpy(exit, entry);
            for (self.product.factors.items) |factor| {
                for (factor.footprint) |slot| {
                    environment.output_test = .{ .slot = slot, .value = false };
                    const low = try self.context.evaluatePartial(factor.relation.returns, environment, scratch, allocator) != .no;
                    environment.output_test.?.value = true;
                    const high = try self.context.evaluatePartial(factor.relation.returns, environment, scratch, allocator) != .no;
                    std.debug.assert(low or high);
                    exit[@intFromEnum(self.mapping[@intFromEnum(slot)])] =
                        if (low and high) .either else if (high) .yes else .no;
                }
                environment.output_test = null;
            }
            return .{ .may_return = true, .may_violate = violation };
        }

        pub fn violates(self: Bound, entry: anytype) bool {
            const input: Environment(@TypeOf(entry), void) = .{ .mapping = self.mapping, .entry = entry, .exit = {} };
            // Entry predicates contain no output coordinates.
            return self.context.evaluate(self.product.violates, input);
        }

        pub fn returns(self: Bound, entry: anytype, exit: anytype) bool {
            for (self.written_frame, 0..) |covered, index| {
                const slot: Slot = @enumFromInt(index);
                if (!covered and entry.read(slot) != exit.read(slot)) return false;
            }
            const input: Environment(@TypeOf(entry), @TypeOf(exit)) = .{ .mapping = self.mapping, .entry = entry, .exit = exit };
            for (self.product.factors.items) |factor| {
                if (!self.context.evaluate(factor.relation.returns, input)) return false;
            }
            return true;
        }
    };

    /// Existentially project private coordinates. Disjoint factors can be
    /// projected independently, including factors with no public cells.
    /// All published footprints are copied into the destination arena.
    pub fn project(self: Product, first_local: usize, context: *decision.Context, arena: std.mem.Allocator) !Product {
        const projected = try (decision.Relation{ .violates = self.violates }).hideLocals(first_local, context);
        var result: Product = .{ .violates = projected.violates };
        for (self.factors.items) |factor| {
            var public_count = factor.footprint.len;
            while (public_count != 0 and @intFromEnum(factor.footprint[public_count - 1]) >= first_local)
                public_count -= 1;
            const relation = if (public_count == factor.footprint.len)
                factor.relation
            else
                try factor.relation.hideLocals(first_local, context);
            if (try isImplicitFrame(relation, factor.footprint[0..public_count], context)) continue;
            try result.factors.append(arena, .{
                .footprint = try arena.dupe(Slot, factor.footprint[0..public_count]),
                .relation = relation,
                .return_domain = try relation.returnDomain(context),
            });
        }
        return result;
    }

    /// Project out private cells and compact the remaining coordinates.
    /// The non-null mapping entries preserve relative order.
    pub fn projectCoordinates(self: Product, mapping: []const ?Slot, context: *decision.Context, arena: std.mem.Allocator) !Product {
        const projected = try (decision.Relation{ .violates = self.violates }).projectCoordinates(mapping, context);
        var result: Product = .{ .violates = projected.violates };
        var scope: std.ArrayList(Slot) = .empty;
        defer scope.deinit(context.allocator);
        for (self.factors.items) |factor| {
            scope.clearRetainingCapacity();
            for (factor.footprint) |slot| {
                if (mapping[@intFromEnum(slot)]) |published|
                    try scope.append(context.allocator, published);
            }
            const relation = try factor.relation.projectCoordinates(mapping, context);
            if (try isImplicitFrame(relation, scope.items, context)) continue;
            try result.factors.append(arena, .{
                .footprint = try arena.dupe(Slot, scope.items),
                .relation = relation,
                .return_domain = try relation.returnDomain(context),
            });
        }
        return result;
    }

    // A standalone identity needs no caller coordinate. Keep larger
    // factors intact to avoid constructing wide equality relations here.
    fn isImplicitFrame(relation: decision.Relation, scope: []const Slot, context: *decision.Context) !bool {
        if (scope.len == 0) return relation.returns == .yes;
        if (scope.len != 1) return false;
        const identity = try (decision.Relation{ .returns = .yes }).frame(scope, context);
        return relation.returns == identity.returns;
    }

    /// Include identity for untouched coordinates in the requested footprint.
    pub fn materialize(self: Product, footprint: []const Slot, context: *decision.Context, arena: std.mem.Allocator) !decision.Relation {
        var result: decision.Relation = .{ .returns = .yes, .violates = self.violates };
        var untouched = footprint;
        for (self.factors.items) |factor| {
            untouched = try merge(arena, untouched, factor.footprint, .difference);
            result.returns = try context.select(result.returns, factor.relation.returns, .no);
        }
        return result.frame(untouched, context);
    }
};

fn overlap(a: []const Slot, b: []const Slot) bool {
    var i: usize = 0;
    var j: usize = 0;
    while (i < a.len and j < b.len) {
        if (a[i] == b[j]) return true;
        if (@intFromEnum(a[i]) < @intFromEnum(b[j])) i += 1 else j += 1;
    }
    return false;
}

fn merge(allocator: std.mem.Allocator, a: []const Slot, b: []const Slot, mode: enum { union_set, difference }) ![]const Slot {
    var result: std.ArrayList(Slot) = .empty;
    defer result.deinit(allocator);
    var i: usize = 0;
    var j: usize = 0;
    while (i < a.len or j < b.len) {
        if (i < a.len and j < b.len and a[i] == b[j]) {
            if (mode == .union_set) try result.append(allocator, a[i]);
            i += 1;
            j += 1;
        } else if (j == b.len or (i < a.len and @intFromEnum(a[i]) < @intFromEnum(b[j]))) {
            try result.append(allocator, a[i]);
            i += 1;
        } else {
            if (mode == .union_set) try result.append(allocator, b[j]);
            j += 1;
        }
    }
    return result.toOwnedSlice(allocator);
}

test "safety factored retention preserves a split-order dependency relation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var context: decision.Context = .{ .allocator = allocator };
    defer context.deinit();
    const cells: []const Slot = &.{ @enumFromInt(0), @enumFromInt(1), @enumFromInt(2), @enumFromInt(3) };
    const dependencies: []const decision.Relation.Dependency = &.{
        .{ .value = cells[0], .domain = cells[2] },
        .{ .value = cells[1], .domain = cells[3] },
    };
    const product = try Product.retention(dependencies, &context, allocator);
    try std.testing.expectEqual(@as(usize, 2), product.factors.items.len);
    const direct = try decision.Relation.retainDependencies(dependencies, cells, &context);
    try std.testing.expectEqualDeep(direct, try product.materialize(cells, &context, allocator));

    // This bridge writes one coordinate read by another contribution.
    // Both must use entry values even though their footprints overlap.
    const connected = [_]decision.Relation.Dependency{
        dependencies[0],
        dependencies[1],
        .{ .value = cells[2], .domain = cells[1] },
    };
    const merged = try Product.retention(&connected, &context, allocator);
    try std.testing.expectEqual(@as(usize, 1), merged.factors.items.len);
    const expected = try decision.Relation.retainDependencies(&connected, cells, &context);
    try std.testing.expectEqualDeep(expected, try merged.materialize(cells, &context, allocator));

    const mapping: []const Slot = &.{ cells[3], cells[1], cells[2], cells[0] };
    const rebound = try product.rebase(mapping, cells.len, &context, allocator);
    try std.testing.expectEqual(@as(usize, 2), rebound.factors.items.len);
    const expected_rebound = try direct.instantiate(mapping, cells, &context);
    try std.testing.expectEqualDeep(expected_rebound, try rebound.materialize(cells, &context, allocator));
    try std.testing.expectError(error.UnprovedSeparation, product.rebase(
        &.{ cells[0], cells[1], cells[2], cells[0] },
        cells.len,
        &context,
        allocator,
    ));
    const subsequent = try merged.then(rebound, &context, allocator);
    try std.testing.expectEqualDeep(try expected.then(expected_rebound, &context), try subsequent.materialize(cells, &context, allocator));
    try std.testing.expectEqualDeep(try expected.then(expected_rebound, &context), try rebound.applySymbolic(expected, cells, &context));
    var may_fail = rebound;
    may_fail.violates = try context.variable(decision.Relation.coordinate(cells[1], .input));
    const full = try may_fail.materialize(cells, &context, allocator);
    const applied = try may_fail.applySymbolic(expected, cells, &context);
    try std.testing.expect(applied.violates != .no and applied.returns != .no);
    try std.testing.expectEqualDeep(try expected.then(full, &context), applied);
}

test "safety product join keeps common factors without losing branch correlation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var context: decision.Context = .{ .allocator = allocator };
    defer context.deinit();
    const slots: []const Slot = &.{ @enumFromInt(0), @enumFromInt(1), @enumFromInt(2), @enumFromInt(3) };
    const common = try Product.retention(&.{.{ .value = slots[0], .domain = slots[3] }}, &context, allocator);
    var yes: Product = .{};
    var no: Product = .{};
    try yes.factors.appendSlice(allocator, common.factors.items);
    try no.factors.appendSlice(allocator, common.factors.items);
    for (slots[1..3]) |slot| {
        const scope = try allocator.dupe(Slot, &.{slot});
        const set = try decision.Relation.fromTransformer(.{ .writes = &.{.{ .slot = slot, .value = .yes }} }, scope, &context);
        const clear = try decision.Relation.fromTransformer(.{ .writes = &.{.{ .slot = slot, .value = .no }} }, scope, &context);
        try yes.append(.{ .footprint = scope, .relation = set }, &context, allocator);
        try no.append(.{ .footprint = scope, .relation = clear }, &context, allocator);
    }
    no.violates = try context.variable(decision.Relation.coordinate(slots[0], .input));
    const joined = try yes.join(no, &context, allocator);
    try std.testing.expectEqual(@as(usize, 2), joined.factors.items.len);
    try std.testing.expectEqualSlices(Slot, &.{ slots[0], slots[3] }, joined.factors.items[0].footprint);
    try std.testing.expectEqualSlices(Slot, slots[1..3], joined.factors.items[1].footprint);

    const full_yes = try yes.materialize(slots, &context, allocator);
    const full_no = try no.materialize(slots, &context, allocator);
    const expected = try full_yes.join(full_no, &context);
    try std.testing.expectEqualDeep(expected, try joined.materialize(slots, &context, allocator));
    const idempotent = try joined.join(joined, &context, allocator);
    try std.testing.expectEqualDeep(joined.factors.items, idempotent.factors.items);
}

test "safety a factored loop stops at semantic coverage across partitions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var context: decision.Context = .{ .allocator = allocator };
    defer context.deinit();
    const slots: []const Slot = &.{ @enumFromInt(0), @enumFromInt(1), @enumFromInt(2), @enumFromInt(3) };
    const body = try Product.retention(&.{
        .{ .value = slots[0], .domain = slots[2] },
        .{ .value = slots[1], .domain = slots[3] },
    }, &context, allocator);
    const identity: Product = .{};
    try std.testing.expect(!try identity.covers(body, &context));
    try std.testing.expect(!try body.covers(identity, &context));
    var header = identity;
    var rounds: usize = 0;
    while (true) : (rounds += 1) {
        const next = try header.then(body, &context, allocator);
        if (try header.covers(next, &context)) break;
        header = try header.join(next, &context, allocator);
        try std.testing.expect(rounds < 3);
    }
    try std.testing.expectEqual(@as(usize, 1), rounds);
    const explicit_body = try body.materialize(slots, &context, allocator);
    const explicit_identity = try decision.Relation.fromTransformer(.{}, slots, &context);
    const expected = try explicit_identity.join(explicit_body, &context);
    try std.testing.expectEqualDeep(expected, try header.materialize(slots, &context, allocator));
    var monolithic: Product = .{};
    try monolithic.append(.{ .footprint = slots, .relation = explicit_body }, &context, allocator);
    try std.testing.expect(try monolithic.covers(body, &context));
    try std.testing.expect(try body.covers(monolithic, &context));
    monolithic.violates = .yes;
    try std.testing.expect(!try body.covers(monolithic, &context));

    // A nonreturning approximation has no output frame to read.
    // Failures can nevertheless depend on entry coordinates.
    const bottom = try Product.fromRelation(.{}, &.{}, &context, allocator);
    try std.testing.expect(!try bottom.readsEntry(slots[0], &context, allocator));
    var failing = bottom;
    failing.violates = try context.variable(decision.Relation.coordinate(slots[0], .input));
    try std.testing.expect(try failing.readsEntry(slots[0], &context, allocator));
    try std.testing.expect(!try failing.readsEntry(slots[1], &context, allocator));
    try std.testing.expect(try identity.covers(bottom, &context));
    try std.testing.expect(!try bottom.covers(identity, &context));
    try std.testing.expect(!try bottom.covers(failing, &context));
    try std.testing.expect(try failing.covers(bottom, &context));
    const returning_or_failing = try body.join(failing, &context, allocator);
    try std.testing.expectEqualDeep(body.factors.items, returning_or_failing.factors.items);
    try std.testing.expectEqual(failing.violates, returning_or_failing.violates);
    const failures_only = try failing.join(bottom, &context, allocator);
    try std.testing.expect(!failures_only.hasNormalReturn());
    try std.testing.expectEqual(failing.violates, failures_only.violates);

    // The second violation sees the state after the first write.
    const clear = try Product.fromTransformer(.{ .writes = &.{.{ .slot = slots[0], .value = .no }} }, &context, allocator);
    const set = try Product.fromTransformer(.{ .writes = &.{.{ .slot = slots[0], .value = .yes }} }, &context, allocator);
    const unreachable_failure = try clear.then(failing, &context, allocator);
    try std.testing.expect(unreachable_failure.isBottom());
    const reached_failure = try set.then(failing, &context, allocator);
    try std.testing.expectEqual(.yes, reached_failure.violates);
    try std.testing.expect(!reached_failure.hasNormalReturn());
    try std.testing.expectEqual(@as(usize, 0), reached_failure.factors.items[0].footprint.len);
    const skipped = try failing.then(set, &context, allocator);
    try std.testing.expectEqualDeep(failing, skipped);
}

test "safety selecting an outcome preserves its frame and earlier violations" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var context: decision.Context = .{ .allocator = std.testing.allocator };
    defer context.deinit();

    const succeeded: Slot = @enumFromInt(0);
    const backing: Slot = @enumFromInt(1);
    const entry_backing = try context.variable(decision.Relation.coordinate(backing, .input));
    const exit_success = try context.variable(decision.Relation.coordinate(succeeded, .input));
    const exit_error = try context.select(exit_success, .no, .yes);
    const failure = try Product.fromTransformer(.{ .writes = &.{.{ .slot = succeeded, .value = .no }} }, &context, allocator);
    const success = try Product.fromTransformer(.{ .writes = &.{
        .{ .slot = succeeded, .value = .yes },
        .{ .slot = backing, .value = .yes },
    } }, &context, allocator);
    var call = try failure.join(success, &context, allocator);
    const error_exit = try call.selectOutcome(exit_error, &context, allocator);
    try std.testing.expect(try error_exit.covers(failure, &context));
    try std.testing.expect(try failure.covers(error_exit, &context));
    const success_exit = try call.selectOutcome(exit_success, &context, allocator);
    try std.testing.expect(!try success_exit.preservesCell(backing, &context));

    call.violates = entry_backing;
    const with_violation = try call.selectOutcome(exit_error, &context, allocator);
    try std.testing.expectEqual(entry_backing, with_violation.violates);
    try std.testing.expect(!try with_violation.establishes(.yes, .yes, &context));
}

test "safety failure frames distinguish bounded writes before and after the split" {
    var work = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer work.deinit();
    const arena = work.allocator();
    var context: decision.Context = .{ .allocator = std.testing.allocator };
    defer context.deinit();

    const tag: Slot = @enumFromInt(0);
    const receipt: Slot = @enumFromInt(1);
    const backing: Slot = @enumFromInt(2);
    const mutates = try Product.forgetWrites(&.{backing}, &context, arena);
    const fail = try Product.fromTransformer(.{ .writes = &.{.{ .slot = tag, .value = .no }} }, &context, arena);
    const succeed = try Product.fromTransformer(.{ .writes = &.{.{ .slot = tag, .value = .yes }} }, &context, arena);
    const tag_is_success = try context.variable(decision.Relation.coordinate(tag, .input));
    const tag_is_error = try context.select(tag_is_success, .no, .yes);

    const conditional = try fail.join(try succeed.then(mutates, &context, arena), &context, arena);
    const on_error = try conditional.selectOutcome(tag_is_error, &context, arena);
    const on_success = try conditional.selectOutcome(tag_is_success, &context, arena);
    try std.testing.expect(try on_error.preservesCell(backing, &context));
    try std.testing.expect(!try on_success.preservesCell(backing, &context));
    try std.testing.expect(try on_success.preservesCell(receipt, &context));

    const before_split = try mutates.then(conditional, &context, arena);
    const after_error = try before_split.selectOutcome(tag_is_error, &context, arena);
    try std.testing.expect(!try after_error.preservesCell(backing, &context));
    try std.testing.expect(try after_error.preservesCell(receipt, &context));
}

test "safety repacking a selected owner preserves the direct return relation" {
    var work = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer work.deinit();
    const arena = work.allocator();
    var context: decision.Context = .{ .allocator = std.testing.allocator };
    defer context.deinit();

    const tag: Slot = @enumFromInt(0);
    const packed_owner: Slot = @enumFromInt(1);
    const backing_live: Slot = @enumFromInt(2);
    const temporary: Slot = @enumFromInt(3);
    const selected = try context.variable(tag);
    const live = try context.variable(backing_live);
    const empty_temporary = try Product.fromTransformer(.{
        .writes = &.{.{ .slot = temporary, .value = .no }},
    }, &context, arena);
    var unpack_writes: [2]decision.Write = undefined;
    const unpack = try Product.fromTransformer(
        try decision.Relation.custodyMoveEffect(packed_owner, temporary, live, &unpack_writes, &context),
        &context,
        arena,
    );
    var repack_writes: [2]decision.Write = undefined;
    const repack = try Product.fromTransformer(
        try decision.Relation.custodyMoveEffect(temporary, packed_owner, live, &repack_writes, &context),
        &context,
        arena,
    );
    const moved = try unpack.then(repack, &context, arena);
    const matched = try Product.branch(selected, moved, .{}, &context, arena);
    const published = try (try empty_temporary.then(matched, &context, arena)).project(3, &context, arena);
    const ready = try context.select(live, try context.variable(packed_owner), .no);
    const safe = try context.select(selected, ready, .yes);
    const direct = try Product.fromTransformer(.{
        .returns = safe,
        .violates = try context.select(safe, .no, .yes),
    }, &context, arena);
    try std.testing.expect(try direct.covers(published, &context));
    try std.testing.expect(try published.covers(direct, &context));

    const moved_twice = try unpack.then(unpack, &context, arena);
    const invalid_match = try Product.branch(selected, moved_twice, .{}, &context, arena);
    const invalid = try (try empty_temporary.then(invalid_match, &context, arena)).project(3, &context, arena);
    const selected_error = try invalid.selectOutcome(try context.select(selected, .no, .yes), &context, arena);
    try std.testing.expectEqual(try context.variable(decision.Relation.coordinate(tag, .input)), selected_error.violates);
}

test "safety sparse rebasing requires every normal and violation coordinate" {
    const a = std.testing.allocator;
    var context: decision.Context = .{ .allocator = a };
    defer context.deinit();
    var work = std.heap.ArenaAllocator.init(a);
    defer work.deinit();
    const arena = work.allocator();
    const result: Slot = @enumFromInt(1);
    const caller: Slot = @enumFromInt(0);
    var effect = try Product.fromTransformer(.{ .writes = &.{.{ .slot = result, .value = .yes }} }, &context, arena);
    const actual = try effect.rebaseSparse(&.{ null, caller }, 1, &context, arena);
    const expected = try Product.fromTransformer(.{ .writes = &.{.{ .slot = caller, .value = .yes }} }, &context, arena);
    try std.testing.expect(try actual.covers(expected, &context));
    try std.testing.expect(try expected.covers(actual, &context));
    try std.testing.expectError(error.MissingCoordinate, effect.rebaseSparse(&.{ null, null }, 1, &context, arena));
    effect.violates = try context.variable(decision.Relation.coordinate(caller, .input));
    try std.testing.expectError(error.MissingCoordinate, effect.rebaseSparse(&.{ null, caller }, 1, &context, arena));
    try std.testing.expectError(error.UnprovedSeparation, effect.rebaseSparse(&.{ caller, caller }, 1, &context, arena));
}

test "safety custody movement transports provenance without minting an origin" {
    const a = std.testing.allocator;
    var context: decision.Context = .{ .allocator = a };
    defer context.deinit();
    var work = std.heap.ArenaAllocator.init(a);
    defer work.deinit();
    const arena = work.allocator();
    const source: Slot = @enumFromInt(0);
    const destination: Slot = @enumFromInt(1);
    const source_origin: Slot = @enumFromInt(2);
    const destination_origin: Slot = @enumFromInt(3);
    const movement = try Product.moveCustody(source, destination, .yes, &.{.{
        .source = source_origin,
        .destination = destination_origin,
    }}, &context, arena);
    const initialized = try context.variable(decision.Relation.coordinate(source, .input));
    const target = try context.variable(decision.Relation.coordinate(destination, .input));
    const old_origin = try context.variable(decision.Relation.coordinate(source_origin, .input));
    const new_origin = try context.variable(decision.Relation.coordinate(destination_origin, .input));
    const ready = try context.select(target, .no, try context.select(new_origin, .no, initialized));
    const source_empty = try context.select(old_origin, .no, .yes);
    for ([_]bool{ false, true }) |witness| {
        const entry_origin = if (witness) old_origin else try context.select(old_origin, .no, .yes);
        const exit_origin = if (witness) new_origin else try context.select(new_origin, .no, .yes);
        const admitted = try context.select(ready, entry_origin, .no);
        try std.testing.expect(try movement.establishes(admitted, try context.select(source_empty, exit_origin, .no), &context));
    }
    try std.testing.expectEqual(ready, try movement.returnDomain(&context));
    try std.testing.expectError(error.UnprovedSeparation, Product.moveCustody(source, destination, .yes, &.{.{
        .source = source_origin,
        .destination = destination,
    }}, &context, arena));
}

test "safety summary projection removes independent implicit frames" {
    const a = std.testing.allocator;
    var context: decision.Context = .{ .allocator = a };
    defer context.deinit();
    var work = std.heap.ArenaAllocator.init(a);
    defer work.deinit();
    const arena = work.allocator();
    const framed: Slot = @enumFromInt(0);
    const changed: Slot = @enumFromInt(1);
    const compound = try decision.Relation.fromTransformer(
        .{ .writes = &.{.{ .slot = changed, .value = .yes }} },
        &.{ framed, changed },
        &context,
    );
    const joined_frame = try Product.fromRelation(compound, &.{ framed, changed }, &context, arena);
    const bound_frame = try joined_frame.rebaseSparse(&.{ null, changed }, 2, &context, arena);
    try std.testing.expect(try joined_frame.covers(bound_frame, &context));
    try std.testing.expect(try bound_frame.covers(joined_frame, &context));
    const identity = try (decision.Relation{ .returns = .yes }).frame(&.{framed}, &context);
    var effect = try Product.fromRelation(identity, &.{framed}, &context, arena);
    const write = try Product.fromTransformer(.{ .writes = &.{.{ .slot = changed, .value = .yes }} }, &context, arena);
    effect = try effect.then(write, &context, arena);
    for ([_]Product{
        try effect.project(2, &context, arena),
        try effect.projectCoordinates(&.{ framed, changed }, &context, arena),
    }) |reduced| {
        try std.testing.expect(try effect.covers(reduced, &context));
        try std.testing.expect(try reduced.covers(effect, &context));
        const bound = try reduced.rebaseSparse(&.{ null, changed }, 2, &context, arena);
        try std.testing.expect(try write.covers(bound, &context));
        try std.testing.expect(try bound.covers(write, &context));
    }
}

test "safety range separation rejects incomplete and shared partition memberships" {
    const a = std.testing.allocator;
    var context: decision.Context = .{ .allocator = a };
    defer context.deinit();
    const partition: []const Product.RangeMembership = &.{
        .{ .source = @enumFromInt(0), .destination = @enumFromInt(2) },
        .{ .source = @enumFromInt(1), .destination = @enumFromInt(3) },
    };
    const separate = try Product.separatedRanges(partition, &context);
    const Valuation = struct {
        bits: u4,

        pub fn read(self: @This(), slot: Slot) bool {
            return self.bits & (@as(u4, 1) << @as(u2, @intCast(@intFromEnum(slot)))) != 0;
        }
    };
    for (0..16) |bits| {
        const source = bits & 3;
        const destination = bits >> 2;
        const expected = source != 0 and destination != 0 and source & destination == 0;
        try std.testing.expectEqual(expected, context.evaluate(separate, Valuation{ .bits = @intCast(bits) }));
    }
    try std.testing.expectEqual(decision.Formula.no, try Product.separatedRanges(&.{}, &context));

    var work = std.heap.ArenaAllocator.init(a);
    defer work.deinit();
    const arena = work.allocator();
    // A producer can return a certified region or an alias of the old
    // region. The caller checks the evaluated result.
    const check = try Product.fromTransformer(.{
        .returns = separate,
        .violates = try context.select(separate, .no, .yes),
    }, &context, arena);
    const old = try context.variable(partition[0].source);
    const other = try context.variable(partition[1].source);
    const entry = try context.select(old, try context.select(other, .no, .yes), .no);
    const admitted = try context.variable(decision.Relation.coordinate(@enumFromInt(4), .input));
    const choice = try context.variable(@enumFromInt(4));
    const producer = try Product.fromTransformer(.{ .writes = &.{
        .{ .slot = partition[0].destination, .value = try context.select(choice, .no, old) },
        .{ .slot = partition[1].destination, .value = choice },
    } }, &context, arena);
    const composed = try producer.then(check, &context, arena);
    const entry_relation = try decision.Relation.fromTransformer(.{ .returns = entry }, &.{}, &context);
    const expected = try context.select(entry_relation.returns, admitted, .no);
    try std.testing.expectEqual(expected, try context.select(entry_relation.returns, try composed.returnDomain(&context), .no));
    try std.testing.expectEqual(try context.select(entry_relation.returns, try context.select(admitted, .no, .yes), .no), try context.select(entry_relation.returns, composed.violates, .no));
}

test "safety authorization consumption is shared by aliases" {
    const allocator = std.testing.allocator;
    var context: decision.Context = .{ .allocator = allocator };
    defer context.deinit();
    var storage = std.heap.ArenaAllocator.init(allocator);
    defer storage.deinit();
    const arena = storage.allocator();

    const left: Slot = @enumFromInt(0);
    const right: Slot = @enumFromInt(1);
    const selector: Slot = @enumFromInt(2);
    const choose_left = try context.variable(selector);
    const choose_right = try context.select(choose_left, .no, .yes);
    const targets = [_]Product.AuthorizationTarget{
        .{ .selected = choose_right, .available = right },
        .{ .selected = choose_left, .available = left },
    };
    const check = try Product.useAuthorization(&targets, .check, &context, arena);
    const consume = try Product.useAuthorization(&targets, .consume, &context, arena);
    const left_live = try context.variable(decision.Relation.coordinate(left, .input));
    const right_live = try context.variable(decision.Relation.coordinate(right, .input));
    const entry_choose_left = try context.variable(decision.Relation.coordinate(selector, .input));
    try std.testing.expectEqual(try context.select(entry_choose_left, left_live, right_live), try consume.returnDomain(&context));
    try std.testing.expect(try check.preservesCell(left, &context));
    try std.testing.expect(try check.preservesCell(right, &context));

    const alias_use = try consume.then(check, &context, arena);
    try std.testing.expectEqual(.no, try alias_use.returnDomain(&context));
    try std.testing.expectEqual(.yes, alias_use.violates);

    const other = try Product.useAuthorization(&.{
        .{ .selected = choose_right, .available = left },
        .{ .selected = choose_left, .available = right },
    }, .consume, &context, arena);
    const independent = try consume.then(other, &context, arena);
    try std.testing.expectEqual(try context.select(left_live, right_live, .no), try independent.returnDomain(&context));

    const unresolved = try Product.useAuthorization(&.{
        .{ .selected = .yes, .available = left },
        .{ .selected = .yes, .available = right },
    }, .consume, &context, arena);
    try std.testing.expectEqual(.no, try unresolved.returnDomain(&context));
    try std.testing.expectEqual(.yes, unresolved.violates);
}

test "safety decision contracts retain custody correlated with the return tag" {
    var context: decision.Context = .{ .allocator = std.testing.allocator };
    defer context.deinit();
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const resident: Slot = @enumFromInt(0);
    const success: Slot = @enumFromInt(1);
    const footprint: []const Slot = &.{ resident, success };
    const established = try decision.Relation.fromTransformer(.{ .writes = &.{
        .{ .slot = resident, .value = .yes },
        .{ .slot = success, .value = .yes },
    } }, footprint, &context);
    const unchanged = try decision.Relation.fromTransformer(.{ .writes = &.{
        .{ .slot = success, .value = .no },
    } }, footprint, &context);
    const body = try established.join(unchanged, &context);
    const entry_live = try context.variable(decision.Relation.coordinate(resident, .input));
    const accepts = try context.select(entry_live, .no, .yes);
    const outcomes = try Product.fromRelation(body, footprint, &context, arena);
    const wrong_error = try decision.Relation.fromTransformer(.{ .writes = &.{
        .{ .slot = resident, .value = .yes },
        .{ .slot = success, .value = .no },
    } }, footprint, &context);
    const wrong = try Product.fromRelation(wrong_error, footprint, &context, arena);
    try std.testing.expectEqual(Product.ContractFailure.unexpected_return, (try wrong.checkContract(accepts, outcomes, &context)).?);

    const tag = try context.variable(success);
    const has_resident = try context.variable(resident);
    const missing_resident = try context.select(has_resident, .no, .yes);
    const observe_success = try decision.Relation.fromTransformer(.{
        .returns = try context.select(tag, has_resident, .no),
        .violates = try context.select(tag, missing_resident, .no),
    }, footprint, &context);
    const observe_unconditionally = try decision.Relation.fromTransformer(.{
        .returns = has_resident,
        .violates = missing_resident,
    }, footprint, &context);
    const call = try outcomes.publishContract(accepts, outcomes, &context, arena);
    const guarded = try call.then(try Product.fromRelation(observe_success, footprint, &context, arena), &context, arena);
    const unguarded = try call.then(try Product.fromRelation(observe_unconditionally, footprint, &context, arena), &context, arena);
    try std.testing.expectEqual(.no, try context.select(accepts, guarded.violates, .no));
    try std.testing.expectEqual(accepts, try context.select(accepts, unguarded.violates, .no));
}

test "safety custody transfer checks exact ownership and authority across all entries" {
    var context: decision.Context = .{ .allocator = std.testing.allocator };
    defer context.deinit();
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const source: Slot = @enumFromInt(1);
    const destination: Slot = @enumFromInt(0);
    const permission: Slot = @enumFromInt(2);
    const footprint: []const Slot = &.{ destination, source, permission };
    const authority = try context.variable(permission);
    const transfer = try decision.Relation.moveCustody(source, destination, authority, footprint, &context);
    try std.testing.expectError(error.UnprovedSeparation, decision.Relation.moveCustody(source, source, authority, footprint, &context));

    const Values = struct {
        entry: u3,
        exit: u3,
        pub fn read(self: @This(), slot: Slot) bool {
            const coordinate = decision.Relation.decodeCoordinate(slot);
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

    const accepts = try transfer.returnDomain(&context);
    const outcomes = try Product.fromRelation(transfer, footprint, &context, arena);
    try std.testing.expectEqual(null, try outcomes.checkContract(accepts, outcomes, &context));
    const repeated = try transfer.then(transfer, &context);
    try std.testing.expectEqual(Product.ContractFailure.stronger_requirement, (try (try Product.fromRelation(repeated, footprint, &context, arena)).checkContract(accepts, outcomes, &context)).?);
    const copy_instead = try decision.Relation.fromTransformer(.{ .writes = &.{.{
        .slot = destination,
        .value = .yes,
    }} }, footprint, &context);
    try std.testing.expectEqual(Product.ContractFailure.unexpected_return, (try (try Product.fromRelation(copy_instead, footprint, &context, arena)).checkContract(accepts, outcomes, &context)).?);
}

test "safety opaque transfers retain dependencies that block later relocation" {
    var context: decision.Context = .{ .allocator = std.testing.allocator };
    defer context.deinit();
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const local: Slot = @enumFromInt(0);
    const occupied: Slot = @enumFromInt(1);
    const value_dependency: Slot = @enumFromInt(2);
    const domain_dependency: Slot = @enumFromInt(3);
    const footprint: []const Slot = &.{ local, occupied, value_dependency, domain_dependency };
    const custody = try decision.Relation.moveCustody(local, occupied, .yes, footprint, &context);
    const retain = try decision.Relation.retainDependencies(&.{.{ .value = value_dependency, .domain = domain_dependency }}, footprint, &context);
    const insert = try custody.then(retain, &context);

    const blocked = try context.variable(domain_dependency);
    const relocate = try decision.Relation.moveCustody(occupied, local, try context.select(blocked, .no, .yes), footprint, &context);
    const composed = try insert.then(relocate, &context);
    const Values = struct {
        bits: u4,
        pub fn read(self: @This(), coordinate_id: Slot) bool {
            const slot = decision.Relation.decodeCoordinate(coordinate_id).slot;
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
    const accepts = try insert.returnDomain(&context);
    const outcomes = try Product.fromRelation(insert, footprint, &context, arena);
    try std.testing.expectEqual(null, try outcomes.checkContract(accepts, outcomes, &context));
    try std.testing.expectEqual(Product.ContractFailure.unexpected_return, (try (try Product.fromRelation(custody, footprint, &context, arena)).checkContract(accepts, outcomes, &context)).?);
}
