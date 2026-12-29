//! Reduced symbolic safety effects with ordered normal and diagnostic outcomes.
const std = @import("std");
const Member = @import("value_ports.zig").Member;
const elementary = @import("effect_instruction.zig");

const Property = elementary.Property;
const Selection = @import("value_ports.zig").Selection;
const FunctionId = @import("../global/graph.zig").GlobalFunctionId;
const DiagnosticId = elementary.DiagnosticId;
const StorageRelation = @import("place.zig").StorageRelation;

// A read retains only writes that can reach it under a later exact
// substitution. Predicates compare coordinates directly, without
// enumerating partitions. Node indices are local to the published DAG.
pub const EffectSummary = struct {
    const Id = enum(u32) { no = 0, yes = 1, _ };
    // Only the fresh name is alpha-renamed. The selected callback is
    // stable across calls and never grants execution by itself.
    const FreshReceipt = struct { name: u32, worker: ?FunctionId = null };
    const Product = struct {
        kind: Property.Kind,
        parts: [2]Id,
    };
    const Node = union(enum) {
        // An ordered field and its siblings within one value.
        product: Product,
        // One linear occurrence plus the rest of the domain. The two
        // edges are directed, but successive extensions commute.
        member: [2]Id,
        // A column is ordered, even though the population is not. All
        // projections of a draw use the same row of the same permutation.
        column: [2]Id,
        draw: Draw,
        constant: bool,
        /// An execution requirement is a predicate, never a storage grant.
        ambient: Property,
        input: u32,
        storage_identity: u32,
        /// The observed generation bounds a different place. It cannot
        /// identify a write target or supply the root's custody or authority.
        lifetime_root: Id,
        /// A plain subplace uses the enclosing footprint and generation.
        /// This establishes neither exact identity nor whole-place custody.
        interior: Id,
        /// Product of dependencies for an unresolved subplace. Neither
        /// coordinate can be used as the storage identity of the subplace.
        /// A name identifies one selection event across copies. Different
        /// names imply neither different addresses nor disjoint ranges.
        dependent: struct { name: u32, parts: [2]Id },
        /// Only the first observation supplies the referent. The second
        /// bounds its lifetime without contributing access permissions.
        restricted: [2]Id,
        /// The bound also witnesses occupancy of this opaque selection.
        borrowed: struct { parts: [2]Id, writable: bool },
        /// A known field and its containing place, in that order. Unlike
        /// opaque dependencies, the field has its own version and custody.
        projected: [2]Id,
        /// A denied grant retains both its previous value and the receipt
        /// responsible for suspension. Neither a grant nor an identity can
        /// be reconstructed from the fact that access is currently denied.
        suspended: struct {
            until: elementary.LoanEnd,
            parts: [2]Id,
            // Protecting the lifetime of a dependency does not make
            // that storage part of the worker's authorized packet.
            lifetime_only: bool = false,
        },
        fresh: u32,
        fresh_receipt: FreshReceipt,
        fresh_custody: u32,
        vacant_custody,
        absent_observation,
        absent_receipt,
        select: struct { read: u32, write: u32, value: Id, fallback: Id, relation: StorageRelation = .identity, control: bool = false },

        fn identityName(node: *Node) ?*u32 {
            return switch (node.*) {
                .fresh, .fresh_custody => |*name| name,
                .fresh_receipt => |*receipt| &receipt.name,
                .dependent => |*selection| &selection.name,
                .draw => |*selection| &selection.name,
                else => null,
            };
        }

        fn operands(node: Node) [2]?Id {
            return switch (node) {
                .lifetime_root, .interior => |base| .{ base, null },
                .dependent => |selection| .{ selection.parts[0], selection.parts[1] },
                .suspended => |selection| .{ selection.parts[0], selection.parts[1] },
                .borrowed => |loan| .{ loan.parts[0], loan.parts[1] },
                .draw => |d| .{ d.column, null },
                .member, .column, .restricted, .projected => |pair| .{ pair[0], pair[1] },
                .product => |pair| .{ pair.parts[0], pair.parts[1] },
                .select => |select| .{ select.value, select.fallback },
                else => .{ null, null },
            };
        }

        fn repeatedView(node: Node, nodes: []const Node) ?Id {
            return switch (node) {
                .lifetime_root, .interior => |base| if (std.meta.activeTag(nodes[@intFromEnum(base)]) == std.meta.activeTag(node)) base else null,
                else => null,
            };
        }

        fn operandPtr(node: *Node, operand: u1) *Id {
            return switch (node.*) {
                .lifetime_root, .interior => |*base| base,
                .dependent => |*selection| &selection.parts[operand],
                .suspended => |*selection| &selection.parts[operand],
                .borrowed => |*loan| &loan.parts[operand],
                .draw => |*d| &d.column,
                .member, .column, .restricted, .projected => |*pair| &pair[operand],
                .product => |*pair| &pair.parts[operand],
                .select => |*select| if (operand == 0) &select.value else &select.fallback,
                else => unreachable,
            };
        }
    };
    fn aliasKey(read: u32, write: u32) u64 {
        const high: u64 = @max(read, write);
        return (high << 32) | @min(read, write);
    }

    fn aliasRegion(ports: []const Property, port: u32) u32 {
        return if (port < ports.len) ports[port].region else port;
    }

    fn predicateKey(ports: []const Property, select: @FieldType(Node, "select")) u66 {
        return if (select.control) controlKey(select.read) else relationKey(aliasRegion(ports, select.read), aliasRegion(ports, select.write), select.relation);
    }

    fn controlKey(port: u32) u66 {
        return (@as(u66, 1) << 65) | port;
    }

    fn relationKey(left: u32, right: u32, relation: StorageRelation) u66 {
        return (@as(u66, @intFromEnum(relation)) << 64) | aliasKey(left, right);
    }

    const Equivalence = struct {
        parents: std.AutoHashMapUnmanaged(u32, u32) = .empty,

        fn deinit(self: *Equivalence, allocator: std.mem.Allocator) void {
            self.parents.deinit(allocator);
        }

        fn representative(self: *const Equivalence, id: u32) u32 {
            var current = id;
            while (self.parents.get(current)) |parent| current = parent;
            return current;
        }

        fn merge(self: *Equivalence, allocator: std.mem.Allocator, left: u32, right: u32) !bool {
            const a = self.representative(left);
            const b = self.representative(right);
            if (a == b) return false;
            try self.parents.put(allocator, @max(a, b), @min(a, b));
            return true;
        }
    };

    const AliasFacts = struct {
        classes: Equivalence = .{},
        separated: std.AutoHashMapUnmanaged(u64, StorageRelation) = .empty,

        fn deinit(self: *AliasFacts, allocator: std.mem.Allocator) void {
            self.classes.deinit(allocator);
            self.separated.deinit(allocator);
        }

        fn get(self: *const AliasFacts, left: u32, right: u32) ?bool {
            return self.relation(left, right, .identity);
        }

        fn relation(self: *const AliasFacts, left: u32, right: u32, kind: StorageRelation) ?bool {
            const a = self.classes.representative(left);
            const b = self.classes.representative(right);
            if (a == b) return true;
            // The caller cannot supply a place inside a new by-value
            // copy. Two fields of the copy can still overlap each other.
            const local_a = Property.isFramePlace(a);
            const local_b = Property.isFramePlace(b);
            if (local_a != local_b or (kind == .identity and local_a)) return false;
            if (Property.isLexicalRegion(a) or Property.isLexicalRegion(b)) return false;
            const known = self.separated.get(aliasKey(a, b)) orelse return null;
            if (kind == .overlap and known != .overlap) return null;
            return false;
        }

        fn establish(self: *AliasFacts, allocator: std.mem.Allocator, left: u32, right: u32, kind: StorageRelation, holds: bool) !void {
            const a = self.classes.representative(left);
            const b = self.classes.representative(right);
            if (!holds) {
                const entry = try self.separated.getOrPut(allocator, aliasKey(a, b));
                if (!entry.found_existing or kind == .overlap) entry.value_ptr.* = kind;
                return;
            }
            if (kind != .identity or !try self.classes.merge(allocator, a, b)) return;
            if (self.separated.count() == 0) return;

            var merged: std.AutoHashMapUnmanaged(u64, StorageRelation) = .empty;
            errdefer merged.deinit(allocator);
            try merged.ensureTotalCapacity(allocator, self.separated.count());
            var pairs = self.separated.iterator();
            while (pairs.next()) |pair| {
                const low = self.classes.representative(@truncate(pair.key_ptr.*));
                const high = self.classes.representative(@intCast(pair.key_ptr.* >> 32));
                std.debug.assert(low != high);
                const entry = merged.getOrPutAssumeCapacity(aliasKey(low, high));
                if (!entry.found_existing or pair.value_ptr.* == .overlap) entry.value_ptr.* = pair.value_ptr.*;
            }
            self.separated.deinit(allocator);
            self.separated = merged;
        }
    };

    pub const DiagnosticBinding = struct {
        context: *anyopaque,
        resolve: *const fn (*anyopaque, std.mem.Allocator, DiagnosticId) anyerror!DiagnosticId,
    };

    // Predicates and linear uses share the same ordered roots. A use of
    // an input survives publication until its producer becomes visible.
    const Use = enum {
        predicate,
        authorization,
        // A previously bound observation must agree. Absence allows
        // the first binding, never a proof of equality for later uses.
        match_if_present,
        // The reaching remainder must have no occurrences. This check
        // belongs to the domain version, independently of its element type.
        exhausted,
        // A cut parameter ranges over an extended population. The
        // operand names the tuple's occupancy, the other root supplies
        // the population before that cut. This binds no Boolean fact.
        supply,
        // A caller may retain this storage in its hidden frame. Keep
        // its identity even when no generation survives on normal exit.
        invalidate,
        // A loan checks the read grant even for an exclusive worker.
        // Its caller may supply lifetime bounds invisible to the lender.
        lend,
        destroy,
        // A named return needs the exact holder. End of lifetime needs
        // absence of any loan, even for an otherwise nonwritable place.
        unloaned,
        holds_copy,
        holds_execution,
        copied,
        completed,

        fn suspension(self: Use) ?elementary.LoanEnd {
            return switch (self) {
                .copied => .copied,
                .completed => .completed,
                else => null,
            };
        }
    };
    const Check = struct {
        operand: Id,
        expected: bool,
        origin: ?DiagnosticId,
        other: ?Id = null,
        use: Use = .predicate,
    };
    const Write = struct { value: Id, previous: ?u32, next: ?u32 = null };
    const WriteOrder = struct { first: ?u32 = null, last: ?u32 = null };
    const Builder = struct {
        effect: EffectSummary = .{},
        interned: std.AutoHashMapUnmanaged(Node, Id) = .empty,
        writes: std.AutoHashMapUnmanaged(u32, Write) = .empty,
        // The last committed roots stay addressable through the entire
        // next transfer. Both vectors refer to this builder's local DAG.
        previous: std.ArrayList(Id) = .empty,
        streaming: bool = false,
        // When set, the two complete versions differ only at writes.
        mirrored: bool = false,
        entry_checks: usize = 0,
        write_order: std.EnumArray(Property.Kind, WriteOrder) = .initFill(.{}),
        next_fresh: u32 = 0,
        demand: ?*?Draw.Request = null,
        // Draws belong to one operand of a replayable step. Population
        // products can share other fresh names across the same call.
        draw_base: ?u32 = null,

        scratch_index: ?Coordinates = null,
        returns_grants: bool = false,
        diagnostic_binding: ?DiagnosticBinding = null,
        lifetimes: ?LifetimeFrame = null,

        passed: std.AutoHashMapUnmanaged(Id, bool) = .empty,
        known_alias: AliasFacts = .{},
        identity_equality: Equivalence = .{},
        inequalities: std.AutoHashMapUnmanaged(CheckKey, void) = .empty,

        checked_predicates: std.AutoHashMapUnmanaged(PredicateKey, usize) = .empty,
        check_hashes: std.ArrayList(u64) = .empty,

        uses: std.ArrayList(Uses) = .empty,
        unreferenced: Id = .no,

        fn distinguish(self: *const Builder, draw: Draw) error{ ResolveDraw, InvalidInterface } {
            const request = self.demand orelse return error.InvalidInterface;
            request.* = draw.request(self.draw_base);
            return error.ResolveDraw;
        }

        // Each edge is addressed by its consumer and operand position.
        // The producer lives in the node; these links index its consumers.
        const Edge = enum(u32) {
            none = std.math.maxInt(u32),
            _,

            fn of(user: Id, arm: u1) Edge {
                return @enumFromInt(@intFromEnum(user) * 2 + @as(u32, arm));
            }

            fn consumer(self: Edge) Id {
                return @enumFromInt(@intFromEnum(self) / 2);
            }
        };

        const Link = struct { previous: Edge = .none, next: Edge = .none };
        const Uses = struct {
            first: Edge = .none,
            // Pinned at publication, then remapped in topological order.
            root: Id = .no,
            predicates: u32 = 0,
            pending_binding: bool = false,
            unresolved: bool = false,
            dead_previous: Id = .no,
            dead_next: Id = .no,
            operands: [2]Link = @splat(.{}),

            fn empty(self: Uses) bool {
                return self.first == .none and self.root == .no;
            }
        };

        fn init(allocator: std.mem.Allocator, ports: []const Property, interface: ?*const EffectSummary) !Builder {
            var builder: Builder = .{ .effect = try initWithInterface(allocator, ports, interface) };
            errdefer builder.effect.deinit(allocator);
            try builder.effect.nodes.appendSlice(allocator, &.{ .{ .constant = false }, .{ .constant = true } });
            return builder;
        }

        // A successful seal transfers the effect arrays to their publication.
        fn deinitScratch(self: *Builder, allocator: std.mem.Allocator) void {
            self.interned.deinit(allocator);
            self.uses.deinit(allocator);
            self.passed.deinit(allocator);
            self.known_alias.deinit(allocator);
            self.identity_equality.deinit(allocator);
            self.inequalities.deinit(allocator);
            self.checked_predicates.deinit(allocator);
            self.check_hashes.deinit(allocator);
            self.writes.deinit(allocator);
            self.previous.deinit(allocator);
            if (self.scratch_index) |*index| index.deinit(allocator);
        }

        fn importPrefix(self: *Builder, allocator: std.mem.Allocator, prefix: *const EffectSummary) !struct { terms: TermCopy, passes: bool } {
            var terms = try self.copyTerms(allocator, prefix, null, null, null, null);
            errdefer terms.deinit(allocator);
            _ = try terms.reduce(self, allocator);
            return .{ .terms = terms, .passes = try terms.recordChecks(self, allocator, prefix, .{}) };
        }

        // Import a frozen predecessor once, including its ordered facts.
        // Subsequent instructions and calls advance roots in this DAG.
        fn openPrefix(self: *Builder, allocator: std.mem.Allocator, prefix: *const EffectSummary) !void {
            std.debug.assert(self.effect.nodes.items.len == 2);
            var imported = try self.importPrefix(allocator, prefix);
            defer imported.terms.deinit(allocator);
            if (!imported.passes or !prefix.has_normal_exit) return self.stop();
            self.effect.checks_only = prefix.checks_only;
            try self.effect.outputs.ensureTotalCapacityPrecise(allocator, prefix.outputs.items.len);
            // This import has no substitution, projection or offset. Each
            // source term occupies its original slot unless redirected.
            self.effect.outputs.appendSliceAssumeCapacity(prefix.outputs.items);
            if (imported.terms.redirects.count() != 0) {
                for (self.effect.outputs.items) |*id| id.* = imported.terms.root(id.*);
            }
        }

        // Roots of the old version need no use counts during a transfer.
        // Only seal can reclaim terms, after the last read of that version.
        fn advance(self: *Builder) void {
            std.debug.assert(!self.streaming and self.effect.has_normal_exit);
            std.mem.swap(std.ArrayList(Id), &self.previous, &self.effect.outputs);
            if (self.mirrored) {
                var changed = self.writes.keyIterator();
                while (changed.next()) |port| self.effect.outputs.items[port.*] = self.previous.items[port.*];
                self.mirrored = false;
            } else self.effect.outputs.clearRetainingCapacity();
            self.entry_checks = self.effect.checks.items.len;
            self.writes.clearRetainingCapacity();
            self.write_order = .initFill(.{});
        }

        fn stop(self: *Builder) void {
            self.effect.has_normal_exit = false;
            self.effect.outputs.clearRetainingCapacity();
            self.streaming = false;
        }

        fn beginStream(self: *Builder) void {
            if (self.streaming) return;
            self.advance();
            self.streaming = true;
        }

        fn extend(self: *Builder, allocator: std.mem.Allocator, instructions: anytype) !void {
            if (!self.effect.has_normal_exit) return;
            self.beginStream();
            const coordinates = try self.effect.portIndex(allocator, &self.scratch_index);
            if (!try applyStream(self, allocator, coordinates, instructions)) self.stop();
        }

        fn instructionsFrom(self: *Builder, allocator: std.mem.Allocator, ops: []const elementary.Instruction) !void {
            if (ops.len == 0) return;
            var stream: elementary.Instruction.Cursor = .{ .remaining = ops };
            try self.extend(allocator, &stream);
        }

        // A write to a value slot has no aliases. Paired observations
        // and their backing predicates must still reduce together.
        fn independent(property: Property) bool {
            return property.storageKind() == null and switch (property.kind) {
                .reference_origin, .generation_snapshot, .backing_valid => false,
                else => true,
            };
        }

        // New evidence can constrain any existing root, even one whose
        // slot is never written. Otherwise the direct write frontier is
        // complete when none of its members can reflect into other slots.
        fn commitFrontier(self: *Builder, allocator: std.mem.Allocator) !bool {
            if (self.previous.items.len == 0 or self.entry_checks != self.effect.checks.items.len) return false;
            var keys = self.writes.keyIterator();
            while (keys.next()) |port| if (!independent(self.effect.ports[port.*])) return false;
            if (self.effect.outputs.items.len == 0) {
                try self.effect.outputs.ensureTotalCapacityPrecise(allocator, self.previous.items.len);
                self.effect.outputs.appendSliceAssumeCapacity(self.previous.items);
            }
            var changed = self.writes.iterator();
            while (changed.next()) |entry| {
                const port = entry.key_ptr.*;
                self.effect.outputs.items[port] = try self.normalizeOutput(allocator, port, entry.value_ptr.value);
            }
            self.mirrored = true;
            return true;
        }

        fn flush(self: *Builder, allocator: std.mem.Allocator) !void {
            if (!self.streaming) return;
            self.streaming = false;
            self.effect.checks_only = self.effect.checks_only and self.writes.count() == 0;
            return self.commitWrites(allocator);
        }

        fn commitWrites(self: *Builder, allocator: std.mem.Allocator) !void {
            if (try self.commitFrontier(allocator)) return;
            const ports = self.effect.ports;
            self.effect.outputs.clearRetainingCapacity();
            try self.effect.outputs.ensureTotalCapacityPrecise(allocator, ports.len);
            for (ports, 0..) |_, port|
                try self.appendOutput(allocator, try self.read(allocator, @intCast(port), ports));
        }

        fn open(allocator: std.mem.Allocator, effect: *const EffectSummary) !Builder {
            var builder = try init(allocator, effect.ports, effect);
            errdefer builder.deinit(allocator);
            try builder.openPrefix(allocator, effect);
            return builder;
        }

        fn deinit(self: *Builder, allocator: std.mem.Allocator) void {
            self.deinitScratch(allocator);
            self.effect.deinit(allocator);
        }

        // A shared cut or a change of coordinate system needs an independent
        // graph. Never retain a view into mutable arrays across this boundary.
        fn freeze(self: *Builder, allocator: std.mem.Allocator) !EffectSummary {
            const result = try self.seal(allocator);
            self.deinitScratch(allocator);
            self.* = .{};
            return result;
        }

        fn enqueueUnreferenced(self: *Builder, id: Id) void {
            const uses = &self.uses.items[@intFromEnum(id)];
            uses.dead_next = self.unreferenced;
            if (self.unreferenced != .no)
                self.uses.items[@intFromEnum(self.unreferenced)].dead_previous = id;
            self.unreferenced = id;
        }

        fn dequeueUnreferenced(self: *Builder, id: Id) void {
            const uses = &self.uses.items[@intFromEnum(id)];
            if (uses.dead_previous == .no) {
                std.debug.assert(self.unreferenced == id);
                self.unreferenced = uses.dead_next;
            } else {
                self.uses.items[@intFromEnum(uses.dead_previous)].dead_next = uses.dead_next;
            }
            if (uses.dead_next != .no)
                self.uses.items[@intFromEnum(uses.dead_next)].dead_previous = uses.dead_previous;
            uses.dead_previous = .no;
            uses.dead_next = .no;
        }

        fn pin(self: *Builder, id: Id) void {
            const index = @intFromEnum(id);
            if (index < 2 or index >= self.uses.items.len) return;
            const uses = &self.uses.items[index];
            if (uses.empty()) self.dequeueUnreferenced(id);
            uses.root = .yes;
        }

        fn link(self: *Builder, edge: Edge) *Link {
            return &self.uses.items[@intFromEnum(edge.consumer())].operands[@intFromEnum(edge) & 1];
        }

        fn connect(self: *Builder, producer: Id, edge: Edge) void {
            if (@intFromEnum(producer) < 2) return;
            const uses = &self.uses.items[@intFromEnum(producer)];
            if (uses.empty()) self.dequeueUnreferenced(producer);
            self.link(edge).* = .{ .next = uses.first };
            if (uses.first != .none) self.link(uses.first).previous = edge;
            uses.first = edge;
        }

        fn disconnect(self: *Builder, producer: Id, edge: Edge) void {
            if (@intFromEnum(producer) < 2) return;
            const uses = &self.uses.items[@intFromEnum(producer)];
            const removed = self.link(edge).*;
            if (removed.previous == .none) {
                uses.first = removed.next;
            } else {
                self.link(removed.previous).next = removed.next;
            }
            if (removed.next != .none) self.link(removed.next).previous = removed.previous;
            self.link(edge).* = .{};
            if (uses.empty()) self.enqueueUnreferenced(producer);
        }

        const CheckKey = struct {
            left: u32,
            right: u32,
        };

        // Equalities already live in identity_equality. Only negative
        // predicates need a pair index. An inequality is not transitive.
        fn knownUnequal(self: *Builder, allocator: std.mem.Allocator, check: Check) !bool {
            const left = @intFromEnum(check.operand);
            const right = @intFromEnum(check.other.?);
            const pair: CheckKey = .{ .left = @min(left, right), .right = @max(left, right) };
            if (check.expected) return self.inequalities.contains(pair);
            return (try self.inequalities.getOrPut(allocator, pair)).found_existing;
        }

        const PredicateKey = struct { left: u64, right: u64, collision: usize = 0 };

        fn seenIdentityPredicate(self: *Builder, allocator: std.mem.Allocator, check: Check) !bool {
            // Exact term pairs were already checked. Interned leaves without
            // private names have no further equivalences under renaming.
            for ([_]Id{ check.operand, check.other.? }) |id| {
                var node = self.effect.nodes.items[@intFromEnum(id)];
                if (node.operands()[0] != null or node.identityName() != null) break;
            } else return false;
            const start = self.check_hashes.items.len;
            try self.check_hashes.resize(allocator, self.effect.nodes.items.len);
            for (self.effect.nodes.items[start..], start..) |node, index|
                self.check_hashes.items[index] = hashNode(node, self.check_hashes.items[0..index], self.effect.ports);
            const left = self.check_hashes.items[@intFromEnum(check.operand)];
            const right = self.check_hashes.items[@intFromEnum(check.other.?)];
            var key: PredicateKey = .{ .left = @min(left, right), .right = @max(left, right) };
            while (self.checked_predicates.get(key)) |index| : (key.collision += 1) {
                const previous = self.effect.checks.items[index];
                if (try self.effect.sameIdentityCheck(allocator, previous, check)) return true;
                var reversed = check;
                reversed.operand = check.other.?;
                reversed.other = check.operand;
                if (try self.effect.sameIdentityCheck(allocator, previous, reversed)) return true;
            }
            try self.checked_predicates.put(allocator, key, self.effect.checks.items.len);
            return false;
        }

        fn appendCheck(self: *Builder, allocator: std.mem.Allocator, original: Check) !void {
            var check = original;
            if (self.diagnostic_binding) |binding| {
                if (check.origin) |origin| check.origin = try binding.resolve(binding.context, allocator, origin);
            }
            try self.effect.checks.append(allocator, check);
        }

        fn followKnownDecision(self: *const Builder, term: Id) Id {
            var current = term;
            while (@intFromEnum(current) < self.effect.nodes.items.len) {
                const node = self.effect.nodes.items[@intFromEnum(current)];
                if (node != .select) break;
                const select = node.select;
                const holds = if (select.control) holds: {
                    const input = self.interned.get(.{ .input = select.read }) orelse break;
                    break :holds self.passed.get(input) orelse break;
                } else self.known_alias.relation(aliasRegion(self.effect.ports, select.read), aliasRegion(self.effect.ports, select.write), select.relation) orelse break;
                current = if (holds) select.value else select.fallback;
            }
            return current;
        }

        fn knownValue(self: *const Builder, term: Id) ?bool {
            return switch (self.followKnownDecision(term)) {
                .no => false,
                .yes => true,
                else => |resolved| self.passed.get(resolved),
            };
        }

        fn proves(self: *const Builder, operand: Id, expected: bool) bool {
            const constant: Id = if (expected) .yes else .no;
            var current = operand;
            while (true) {
                current = self.followKnownDecision(current);
                if (current == constant) return true;
                if (self.passed.get(current)) |value| return value == expected;
                if (@intFromEnum(current) >= self.effect.nodes.items.len) return false;
                const node = self.effect.nodes.items[@intFromEnum(current)];
                if (node != .select) return false;
                const select = node.select;
                if (select.value != constant and self.passed.get(select.value) != expected) return false;
                current = select.fallback;
            }
        }

        fn compareIdentityLeaves(self: *const Builder, left: Id, right: Id) ?Id {
            if (left == right or self.identity_equality.representative(@intFromEnum(left)) ==
                self.identity_equality.representative(@intFromEnum(right))) return .yes;
            const left_node = self.effect.nodes.items[@intFromEnum(left)];
            const right_node = self.effect.nodes.items[@intFromEnum(right)];
            if (left_node == .select or right_node == .select or left_node == .draw or right_node == .draw) return null;
            if (left_node == .fresh or right_node == .fresh or left_node == .fresh_receipt or right_node == .fresh_receipt) return .no;
            if ((left_node == .fresh_custody and right_node == .vacant_custody) or
                (right_node == .fresh_custody and left_node == .vacant_custody)) return .no;
            // An erased role still names a symbolic place. Only a fixed
            // place is unconditionally inhabited before substitution.
            if (left_node == .absent_observation and self.framePlace(right_node) or
                right_node == .absent_observation and self.framePlace(left_node)) return .no;
            if (left_node == .storage_identity and right_node == .storage_identity) {
                // A later call can identify two symbolic coordinates.
                // Lexical positions and proven separation remain distinct.
                const equal = self.known_alias.get(
                    aliasRegion(self.effect.ports, left_node.storage_identity),
                    aliasRegion(self.effect.ports, right_node.storage_identity),
                ) orelse return null;
                return if (equal) .yes else .no;
            }
            if (left_node == .input and right_node == .input and
                self.effect.ports[left_node.input].sharesFrontier(self.effect.ports[right_node.input]) and
                self.known_alias.get(aliasRegion(self.effect.ports, left_node.input), aliasRegion(self.effect.ports, right_node.input)) == true) return .yes;
            return null;
        }

        fn reduceIdentityCheck(self: *Builder, allocator: std.mem.Allocator, left: Id, right: Id) !?Id {
            // Equal dependency sets do not imply equal positions or equal
            // element generations. Never reduce such a comparison to true.
            if (self.unresolved(left) or self.unresolved(right)) return error.UnsupportedInheritedAccess;
            if (self.compareIdentityLeaves(left, right)) |result| return result;
            if (self.drawOperand(left, right)) |draw| return self.distinguish(draw);
            if (self.effect.nodes.items[@intFromEnum(left)] != .select and self.effect.nodes.items[@intFromEnum(right)] != .select)
                return null;
            const Pair = struct { left: Id, right: Id };
            const root: Pair = .{ .left = left, .right = right };
            var pending: std.ArrayList(Pair) = .empty;
            defer pending.deinit(allocator);
            var results: std.AutoHashMapUnmanaged(Pair, Id) = .empty;
            defer results.deinit(allocator);
            try pending.append(allocator, root);
            while (pending.items.len != 0) {
                const pair = pending.items[pending.items.len - 1];
                if (self.compareIdentityLeaves(pair.left, pair.right)) |result| {
                    try results.put(allocator, pair, result);
                    _ = pending.pop();
                    continue;
                }
                const lhs = self.effect.nodes.items[@intFromEnum(pair.left)];
                const rhs = self.effect.nodes.items[@intFromEnum(pair.right)];
                const left_key: ?u66 = if (lhs == .select) predicateKey(self.effect.ports, lhs.select) else null;
                const right_key: ?u66 = if (rhs == .select) predicateKey(self.effect.ports, rhs.select) else null;
                const key = if (left_key) |key|
                    @min(key, right_key orelse key)
                else
                    right_key orelse return null;
                const decision = if (left_key == key) lhs.select else rhs.select;

                const selected: Pair = .{
                    .left = if (left_key == key) lhs.select.value else pair.left,
                    .right = if (right_key == key) rhs.select.value else pair.right,
                };
                const fallback: Pair = .{
                    .left = if (left_key == key) lhs.select.fallback else pair.left,
                    .right = if (right_key == key) rhs.select.fallback else pair.right,
                };
                const yes = results.get(selected) orelse {
                    try pending.append(allocator, selected);
                    continue;
                };
                const no = results.get(fallback) orelse {
                    try pending.append(allocator, fallback);
                    continue;
                };
                const result = if (yes == no) yes else try self.intern(allocator, .{ .select = .{
                    .relation = decision.relation,
                    .control = decision.control,
                    .read = decision.read,
                    .write = decision.write,
                    .value = yes,
                    .fallback = no,
                } });
                try results.put(allocator, pair, result);
                _ = pending.pop();
            }
            return results.get(root).?;
        }

        fn checkAvailable(self: *Builder, allocator: std.mem.Allocator, port: u32, available: bool, diagnostic: ?DiagnosticId) !bool {
            return self.checkAvailability(allocator, try self.read(allocator, port, self.effect.ports), self.effect.ports[port].kind, available, diagnostic);
        }

        fn checkAvailability(self: *Builder, allocator: std.mem.Allocator, value: Id, kind: Property.Kind, available: bool, diagnostic: ?DiagnosticId) !bool {
            return self.recordCheck(allocator, .{
                .operand = value,
                .expected = !available,
                .origin = diagnostic,
                .other = try self.intern(allocator, if (kind.isCustody()) .vacant_custody else .absent_receipt),
            });
        }

        fn drawOperand(self: *const Builder, first: Id, second: ?Id) ?Draw {
            if (self.effect.has_draws) {
                for ([_]?Id{ first, second }) |maybe| {
                    const node = self.effect.nodes.items[@intFromEnum(maybe orelse continue)];
                    if (node == .draw) return node.draw;
                }
            }
            return null;
        }

        // Earlier checks constrain only paths that reach this check.
        fn recordCheck(self: *Builder, allocator: std.mem.Allocator, incoming: Check) !bool {
            if (incoming.use == .supply) {
                const tuple = self.effect.nodes.items[@intFromEnum(incoming.operand)];
                if (tuple != .input or self.effect.ports[tuple.input].kind != .value_occupied or
                    incoming.origin != null or incoming.other == null) return error.InvalidInterface;
                const extent = try self.effect.populationExtent(incoming.other.?);
                if (extent.count == 0 or extent.entry == null) return error.InvalidInterface;
                try self.appendCheck(allocator, incoming);
                return true;
            }
            if (incoming.use == .exhausted) {
                if (incoming.origin == null or incoming.other != null or incoming.expected) return error.InvalidInterface;
                if (incoming.operand == .no) return true;
                switch (self.effect.nodes.items[@intFromEnum(incoming.operand)]) {
                    .input => |i| {
                        if (self.effect.ports[i].kind != .remainder) return error.InvalidInterface;
                        try self.appendCheck(allocator, incoming);
                        return true;
                    },
                    .draw => |draw| if (!draw.tail) return error.InvalidInterface,
                    .member => {},
                    else => return error.InvalidInterface,
                }
                // A nonempty suffix owes at least one member regardless
                // of its permutation. No selection is needed to fail here.
                return self.recordAtomicCheck(allocator, .{ .operand = .yes, .expected = false, .origin = incoming.origin });
            }
            if (self.drawOperand(incoming.operand, incoming.other)) |draw| return draw.checkRows(self, allocator, incoming);
            if (incoming.use == .invalidate) {
                try self.invalidate(allocator, incoming.operand);
                return true;
            }
            if (incoming.use.suspension() != null) {
                try self.appendCheck(allocator, .{ .operand = self.followKnownDecision(incoming.operand), .origin = null, .expected = true, .use = incoming.use });
                self.returns_grants = true;
                return true;
            }
            var original = incoming;
            var operand = try self.reachingGrant(allocator, self.followKnownDecision(incoming.operand));
            // An entitlement check neither mutates nor retires its anchor.
            // A real reservation still hides the underlying grant.
            if (original.use == .authorization) {
                while (self.effect.nodes.items[@intFromEnum(operand)] == .suspended) {
                    const loan = self.effect.nodes.items[@intFromEnum(operand)].suspended;
                    if (!loan.lifetime_only) break;
                    operand = loan.parts[0];
                }
            }
            original.operand = operand;
            switch (original.use) {
                .match_if_present => {
                    if (original.other == null or !original.expected) return error.InvalidInterface;
                    const previous = self.effect.nodes.items[@intFromEnum(operand)];
                    original.other = self.followKnownDecision(original.other.?);
                    if (previous == .absent_observation or operand == original.other.?) return true;
                    if (previous == .input or previous == .select) {
                        // This implication is directional. It is idempotent
                        // but cannot enter the symmetric equality relation.
                        for (self.effect.checks.items) |prior| {
                            if (prior.use == .match_if_present and prior.operand == operand and prior.other == original.other) return true;
                        }
                        try self.appendCheck(allocator, original);
                        return true;
                    }
                    original.use = .predicate;
                },
                .unloaned, .holds_copy, .holds_execution => {
                    const grant = self.effect.nodes.items[@intFromEnum(operand)];
                    if (grant == .input or grant == .select) {
                        try self.appendCheck(allocator, original);
                        return true;
                    }
                    if (original.use == .unloaned and grant == .constant) return true;
                    if (grant == .suspended and !grant.suspended.lifetime_only and original.use != .unloaned and
                        (original.use == .holds_copy) == (grant.suspended.until == .copied))
                        return self.recordAtomicCheck(allocator, .{
                            .operand = grant.suspended.parts[1],
                            .other = original.other.?,
                            .expected = true,
                            .origin = original.origin,
                        });
                    return self.recordAtomicCheck(allocator, .{ .operand = .no, .expected = true, .origin = original.origin });
                },
                else => {},
            }
            // A whole-place renewal cannot equal a saved composite
            // observation. Resolve disjoint constructors before trying
            // to project the two operands in lockstep.
            if (original.other) |other| {
                const lhs = self.effect.nodes.items[@intFromEnum(operand)];
                const rhs = self.effect.nodes.items[@intFromEnum(self.followKnownDecision(other))];
                if ((lhs == .fresh and rhs == .projected) or (rhs == .fresh and lhs == .projected))
                    return self.recordAtomicCheck(allocator, .{ .operand = .no, .expected = original.expected, .origin = original.origin });
            }
            if (!self.unresolved(operand)) return self.recordAtomicCheck(allocator, original);
            const kind = Projection.shape(self, operand);
            if (kind == .dependent or kind == .borrowed or kind == .restricted) {
                if (!original.expected) return error.UnsupportedInheritedAccess;
                if (original.other) |rhs| {
                    const observation: Observation = .{ .origin = operand, .snapshot = rhs };
                    const pair = try observation.split(self, allocator, kind);
                    for ([_]Observation{ pair.target, pair.bound }) |part| {
                        if (!try self.recordCheck(allocator, .{ .operand = part.origin, .other = part.snapshot, .expected = true, .origin = original.origin })) return false;
                    }
                } else {
                    if (kind != .restricted) return error.UnsupportedInheritedAccess;
                    for (0..2) |index| {
                        const part = try Projection.component(self, allocator, operand, kind, @intCast(index));
                        if (!try self.recordCheck(allocator, .{ .operand = part, .expected = true, .origin = original.origin })) return false;
                    }
                }
                return true;
            }
            if (kind != .projected) return error.UnsupportedInheritedAccess;
            // Each component sees exactly the original guard. Negating
            // the conjunction would require a disjunction.
            if (!original.expected) return error.UnsupportedProjection;
            const field = try Projection.component(self, allocator, operand, .projected, 0);
            if (original.other) |rhs| {
                const right = self.effect.nodes.items[@intFromEnum(self.followKnownDecision(rhs))];
                // A location check names an exact field, independently
                // of the generation and backing checks on its container.
                if (right == .storage_identity and self.effect.ports[right.storage_identity].kind == .value_generation)
                    return self.recordAtomicCheck(allocator, .{ .operand = field, .other = rhs, .expected = true, .origin = original.origin });
                if (!try self.recordAtomicCheck(allocator, .{ .operand = field, .other = try Projection.component(self, allocator, rhs, .projected, 0), .expected = true, .origin = original.origin })) return false;
                return self.recordCheck(allocator, .{ .operand = try Projection.component(self, allocator, operand, .projected, 1), .other = try Projection.component(self, allocator, rhs, .projected, 1), .expected = true, .origin = original.origin });
            }
            // Occupancy requires an occupied container and a live token.
            if (!try self.recordCheck(allocator, .{ .operand = try Projection.component(self, allocator, operand, .projected, 1), .expected = true, .origin = original.origin })) return false;
            return self.recordAtomicCheck(allocator, .{ .operand = field, .other = try self.intern(allocator, .vacant_custody), .expected = false, .origin = original.origin });
        }

        fn recordAtomicCheck(self: *Builder, allocator: std.mem.Allocator, original: Check) !bool {
            var check = original;
            check.operand = self.followKnownDecision(check.operand);
            if (check.other) |id| check.other = self.followKnownDecision(id);
            if (self.drawOperand(check.operand, check.other)) |draw| return draw.checkRows(self, allocator, check);
            if (self.unresolved(check.operand)) return error.UnsupportedInheritedAccess;
            if (check.other) |other| {
                // A destructor consumes the token at this point, even when
                // an earlier check already proved availability. Keep that
                // use rooted until substitution resolves its provenance.
                if (check.use == .destroy) {
                    const token = self.effect.nodes.items[@intFromEnum(check.operand)];
                    // A choice of local tokens has no caller disposition.
                    // Availability alone is insufficient for a mixed choice.
                    if (token == .fresh_custody or (token == .select and
                        try self.effect.provesTerm(allocator, .{ .prefix = self }, check.operand, .fresh_custody) == true)) return true;
                    if (token != .vacant_custody) {
                        try self.appendCheck(allocator, check);
                        return true;
                    }
                    check.use = .predicate;
                }
                if (try self.reduceIdentityCheck(allocator, check.operand, other)) |condition| {
                    check.operand = condition;
                    check.other = null;
                } else {
                    check.other = other;
                    if (try self.knownUnequal(allocator, check)) {
                        if (!check.expected) return true;
                        check.operand = .no;
                        check.other = null;
                        try self.appendCheck(allocator, check);
                        return false;
                    }
                    if (!try self.seenIdentityPredicate(allocator, check))
                        try self.appendCheck(allocator, check);
                    if (check.expected)
                        _ = try self.identity_equality.merge(allocator, @intFromEnum(check.operand), @intFromEnum(other));
                    return true;
                }
            }
            // A failed hit followed by another condition is a conjunction
            // on the returning path. Expose both obligations in order so
            // the next memory read sees every proved separation.
            while (check.use == .predicate) {
                const node = self.effect.nodes.items[@intFromEnum(check.operand)];
                if (node != .select or node.select.control) break;
                var edge = node.select;
                if (edge.value != (if (check.expected) Id.no else Id.yes) or @intFromEnum(edge.fallback) < 2) break;
                check.operand = edge.fallback;
                edge.fallback = if (check.expected) .yes else .no;
                if (!try self.recordAtomicCheck(allocator, .{
                    .operand = try self.intern(allocator, .{ .select = edge }),
                    .expected = check.expected,
                    .origin = check.origin,
                })) return false;
                check.operand = self.followKnownDecision(check.operand);
            }
            // A boolean selection with known arms constrains its decision
            // on this path. All correlated outputs use that same input.
            const predicate = self.effect.nodes.items[@intFromEnum(check.operand)];
            if (predicate == .suspended) {
                if (!check.expected) return true;
                try self.appendCheck(allocator, check);
                return false;
            }
            if (check.use != .lend and predicate == .select and predicate.select.control) {
                const edge = predicate.select;
                if (self.knownValue(edge.value)) |yes| {
                    if (self.knownValue(edge.fallback)) |no| {
                        if (yes == no) {
                            check.operand = if (yes) .yes else .no;
                        } else {
                            check.operand = try self.intern(allocator, .{ .input = edge.read });
                            check.expected = check.expected == yes;
                        }
                    }
                }
            }
            if (self.proves(check.operand, check.expected)) {
                // A loan implies a read grant. The converse is false. Keep
                // the lender's duty even after an ordinary read succeeded.
                if (check.use == .lend and (predicate == .input or predicate == .select)) {
                    for (self.effect.checks.items) |prior|
                        if (prior.use == .lend and prior.operand == check.operand) return true;
                    try self.appendCheck(allocator, check);
                }
                return true;
            }
            if (check.operand == (if (check.expected) Id.no else Id.yes)) {
                try self.appendCheck(allocator, check);
                return false;
            }
            if (check.use == .authorization) {
                // A proof of entitlement is not a memory access. Do not
                // fold a subsequent real read or write into this root.
                for (self.effect.checks.items) |prior| {
                    if (prior.use == .authorization and prior.operand == check.operand and prior.expected == check.expected) return true;
                }
                try self.appendCheck(allocator, check);
                return true;
            }
            const entry = try self.passed.getOrPut(allocator, check.operand);
            if (entry.found_existing) {
                if (entry.value_ptr.* == check.expected) return true;
                try self.appendCheck(allocator, check);
                return false;
            }
            entry.value_ptr.* = check.expected;
            if (@intFromEnum(check.operand) < self.effect.nodes.items.len) {
                const node = self.effect.nodes.items[@intFromEnum(check.operand)];
                if (node == .select) {
                    const select = node.select;
                    if (self.knownValue(select.value)) |selected| {
                        if (self.knownValue(select.fallback)) |fallback| {
                            const relation_holds = check.expected == selected;
                            // Successful separation also rules out identity.
                            // Successful overlap cannot merge identity classes.
                            if (!select.control and selected != fallback and (select.relation == .identity or !relation_holds))
                                try self.known_alias.establish(
                                    allocator,
                                    aliasRegion(self.effect.ports, select.read),
                                    aliasRegion(self.effect.ports, select.write),
                                    select.relation,
                                    relation_holds,
                                );
                        }
                    }
                }
            }
            try self.appendCheck(allocator, check);
            return true;
        }

        fn appendOutput(self: *Builder, allocator: std.mem.Allocator, original: Id) !void {
            const port = self.effect.outputs.items.len;
            try self.effect.outputs.append(allocator, try self.normalizeOutput(allocator, port, original));
            if (port < self.effect.ports.len) try self.reduceBounds(allocator, port);
        }

        fn normalizeOutput(self: *Builder, allocator: std.mem.Allocator, port: usize, original: Id) !Id {
            // Both a local write and a call can expose an earlier occurrence
            // of the same decision below an unrelated selection. Eliminate
            // impossible arms before testing the root for a surviving duty.
            const root = self.followKnownDecision(try self.reduceDecisionRoot(allocator, original));
            // Raw term graphs can publish roots before assigning ports.
            const grant = port < self.effect.ports.len and self.effect.ports[port].kind.isGrant();
            const resolved = if (self.returns_grants and grant)
                try self.reachingGrant(allocator, root)
            else
                root;
            var term = resolved;
            // Checked entry values are interchangeable on a normal exit.
            // Keep conditional updates in their storage coordinates so a
            // subsequent write can reduce their alias predicates locally.
            if (@intFromEnum(resolved) < self.effect.nodes.items.len and
                self.effect.nodes.items[@intFromEnum(resolved)] == .input)
            {
                const representative = self.identity_equality.representative(@intFromEnum(resolved));
                if (self.effect.nodes.items[representative] == .input)
                    term = @enumFromInt(representative);
            }
            // Availability proved at an earlier access is not the grant.
            // A subsequent loan still needs the actual holder's bounds.
            return if (grant)
                term
            else if (self.passed.get(term)) |value|
                if (value) .yes else .no
            else
                term;
        }

        // A backing predicate is a conjunction of live bits. A temporal
        // obligation is a pair. Never discard an observed generation
        // just because another bound names the same storage, or vice versa.
        fn reduceBounds(self: *Builder, allocator: std.mem.Allocator, port: usize) !void {
            const outputs = self.effect.outputs.items;
            const value = outputs[port];
            const node = self.effect.nodes.items[@intFromEnum(value)];
            if (node != .restricted and node != .interior) return;
            const property = self.effect.ports[port];
            if (property.kind == .backing_valid) {
                const reduced = try self.reduceSupport(allocator, [1]Id{value});
                outputs[port] = reduced[0];
                return;
            }
            const origin = property.kind == .reference_origin;
            if (!origin and property.kind != .generation_snapshot) return;
            // Wait for both producers, in either port order. An isolated
            // interface projection cannot prove equality of two bounds.
            const coordinates = try self.effect.portIndex(allocator, &self.scratch_index);
            const other = coordinates.get(.{
                .region = property.region,
                .kind = if (origin) .generation_snapshot else .reference_origin,
            }) orelse return;
            if (other >= port) return;
            const target = if (origin) port else other;
            const version = if (origin) other else port;
            const pair = try self.reduceSupport(allocator, [2]Id{ outputs[target], outputs[version] });
            outputs[target] = pair[0];
            outputs[version] = pair[1];
        }

        fn splitRestrictions(self: *const Builder, root: anytype) ?[2]@TypeOf(root) {
            var parts: [2]@TypeOf(root) = undefined;
            for (root, 0..) |value, index| {
                const node = self.effect.nodes.items[@intFromEnum(value)];
                if (node != .restricted) return null;
                parts[0][index] = node.restricted[0];
                parts[1][index] = node.restricted[1];
            }
            return parts;
        }

        // Restriction acts on a distinguished target by union of lifetime
        // requirements. Only decompose pure restrictions. Guarded terms,
        // grants, borrowed occupancy and selection events stay atomic.
        fn reduceSupport(self: *Builder, allocator: std.mem.Allocator, root: anytype) !@TypeOf(root) {
            const Term = @TypeOf(root);
            const predicate = root.len == 1;
            if (predicate) {
                const pair = self.splitRestrictions(root) orelse return root;
                if (pair[0][0] == .yes or pair[1][0] == .no) return pair[1];
                if (pair[1][0] == .yes or pair[0][0] == .no or pair[0][0] == pair[1][0]) return pair[0];
                if (self.splitRestrictions(pair[0]) == null and self.splitRestrictions(pair[1]) == null) return root;
            }

            // The referent is distinguished. Even if it occurs again as
            // an anchor, a requirement never supplies its access rights.
            var pending: std.ArrayList(Term) = .empty;
            defer pending.deinit(allocator);
            var result: ?Term = null;
            if (predicate) {
                try pending.append(allocator, root);
            } else {
                // An interior view changes identity precision, never the
                // temporal carrier. Keep it on the target alone, outside
                // the set of bounds. A cast must not hide a restriction.
                var target = root;
                var interior = false;
                while (true) {
                    const node = self.effect.nodes.items[@intFromEnum(target[0])];
                    if (node == .interior) {
                        interior = true;
                        target[0] = node.interior;
                        continue;
                    }
                    const parts = self.splitRestrictions(target) orelse break;
                    try pending.append(allocator, parts[1]);
                    target = parts[0];
                }
                if (pending.items.len == 0) return root;
                if (interior) target[0] = try self.intern(allocator, .{ .interior = target[0] });
                result = target;
            }

            // Visit each pair once, including a DAG used on both sides.
            // A fixed place has one current generation. Two distinct
            // fresh names already witness an impossible conjunction.
            // Keep both as evidence, including after substitution.
            // This rule neither retires a resource nor fails a path
            // that merely carries the expired observation.
            const Key = union(enum) { exact: Term, version_of: Id };
            const Support = union(enum) { first: Id, complete };
            var seen: std.AutoHashMapUnmanaged(Key, Support) = .empty;
            defer seen.deinit(allocator);
            while (pending.pop()) |incoming| {
                var term = incoming;
                if (!predicate) {
                    while (self.effect.nodes.items[@intFromEnum(term[0])] == .interior)
                        term[0] = self.effect.nodes.items[@intFromEnum(term[0])].interior;
                }
                const fixed = !predicate and self.effect.nodes.items[@intFromEnum(term[0])] == .storage_identity and
                    self.effect.nodes.items[@intFromEnum(term[1])] == .fresh;
                const key: Key = if (fixed) .{ .version_of = term[0] } else .{ .exact = term };
                const entry = try seen.getOrPut(allocator, key);
                if (entry.found_existing) {
                    if (predicate or entry.value_ptr.* == .complete or entry.value_ptr.first == term[1]) continue;
                    entry.value_ptr.* = .complete;
                } else entry.value_ptr.* = if (fixed) .{ .first = term[1] } else .complete;
                if (self.splitRestrictions(term)) |parts| {
                    try pending.appendSlice(allocator, &.{ parts[1], parts[0] });
                } else {
                    if (predicate and term[0] == .yes) continue;
                    if (predicate and term[0] == .no) return term;
                    if (result) |*base| {
                        for (base, term) |*id, bound|
                            id.* = try self.intern(allocator, .{ .restricted = .{ id.*, bound } });
                    } else result = term;
                }
            }
            return result orelse @splat(.yes);
        }

        fn fresh(self: *Builder, allocator: std.mem.Allocator) !Id {
            return self.freshIdentity(allocator, .fresh);
        }

        fn freshIdentity(self: *Builder, allocator: std.mem.Allocator, comptime kind: enum { fresh, fresh_custody }) !Id {
            return self.intern(allocator, @unionInit(Node, @tagName(kind), try self.freshName()));
        }

        fn freshName(self: *Builder) !u32 {
            const name = self.next_fresh;
            self.next_fresh = std.math.add(u32, name, 1) catch return error.GraphTooLarge;
            return name;
        }

        fn intern(self: *Builder, allocator: std.mem.Allocator, original: Node) !Id {
            if (original.repeatedView(self.effect.nodes.items)) |base| return base;
            if (original == .constant) return if (original.constant) .yes else .no;
            var node = original;
            if (node == .select) {
                const key = predicateKey(self.effect.ports, node.select);
                node.select.value = self.followDecision(node.select.value, key, true);
                node.select.fallback = self.followDecision(node.select.fallback, key, false);
                if (node.select.value == node.select.fallback) return node.select.value;
                // Restoring an aliased writer restores the reader too.
                // This holds only for storage properties with identical
                // values on equal places, never mere range overlap.
                const edge = node.select;
                if (!edge.control and edge.relation == .identity and edge.read < self.effect.ports.len and edge.write < self.effect.ports.len) {
                    if (self.effect.ports[edge.read].sharesFrontier(self.effect.ports[edge.write])) {
                        var hit = self.effect.nodes.items[@intFromEnum(edge.value)];
                        var miss = self.effect.nodes.items[@intFromEnum(edge.fallback)];
                        // The same restriction applied to equal grants is
                        // equal too. Keep distinct receipts and phases apart.
                        while (hit == .suspended and miss == .suspended and
                            hit.suspended.until == miss.suspended.until and
                            hit.suspended.lifetime_only == miss.suspended.lifetime_only and
                            hit.suspended.parts[1] == miss.suspended.parts[1])
                        {
                            hit = self.effect.nodes.items[@intFromEnum(hit.suspended.parts[0])];
                            miss = self.effect.nodes.items[@intFromEnum(miss.suspended.parts[0])];
                        }
                        if (hit == .input and hit.input == edge.write and miss == .input and miss.input == edge.read)
                            return edge.fallback;
                    }
                }
            }
            const result = try self.interned.getOrPut(allocator, node);
            if (!result.found_existing) {
                result.value_ptr.* = try self.appendTerm(allocator, node);
            }
            return result.value_ptr.*;
        }

        fn predicateBit(key: u66) u32 {
            const padded: u128 = key;
            const hash = std.hash.Wyhash.hash(0, std.mem.asBytes(&padded));
            return @as(u32, 1) << @as(u5, @truncate(hash));
        }

        fn unresolved(self: *const Builder, id: Id) bool {
            return @intFromEnum(id) >= 2 and self.uses.items[@intFromEnum(id)].unresolved;
        }

        fn predicateMask(self: *const Builder, id: Id) u32 {
            const index = @intFromEnum(id);
            if (index < 2) return 0;
            return self.uses.items[index].predicates;
        }

        fn refreshPredicates(self: *Builder, id: Id, key: u66) bool {
            const index = @intFromEnum(id);
            const select = self.effect.nodes.items[index].select;
            self.uses.items[index].unresolved = self.unresolved(select.value) or self.unresolved(select.fallback);
            const mask = predicateBit(key) | self.predicateMask(select.value) | self.predicateMask(select.fallback);
            const changed = self.uses.items[index].predicates != mask;
            self.uses.items[index].predicates = mask;
            return changed;
        }

        fn appendTerm(self: *Builder, allocator: std.mem.Allocator, node: Node) !Id {
            const index = std.math.cast(u32, self.effect.nodes.items.len) orelse return error.GraphTooLarge;
            if (index >= std.math.maxInt(u32) / 2) return error.GraphTooLarge;
            try self.effect.nodes.append(allocator, node);
            if (node == .draw) self.effect.has_draws = true;
            const previous_len = self.uses.items.len;
            try self.uses.resize(allocator, self.effect.nodes.items.len);
            @memset(self.uses.items[previous_len..], .{});
            const id: Id = @enumFromInt(index);
            self.enqueueUnreferenced(id);
            self.uses.items[index].unresolved = node == .lifetime_root or node == .interior or node == .dependent or node == .restricted or node == .borrowed or node == .projected;
            for (node.operands(), 0..) |maybe_producer, slot| {
                if (maybe_producer) |producer| self.connect(producer, Edge.of(id, @intCast(slot)));
            }
            if (node == .select)
                _ = self.refreshPredicates(id, predicateKey(self.effect.ports, node.select));
            return id;
        }

        fn replaceOperand(self: *Builder, edge: Edge, producer: Id) void {
            const node = &self.effect.nodes.items[@intFromEnum(edge.consumer())];
            const operand = node.operandPtr(@truncate(@intFromEnum(edge)));
            if (operand.* == producer) return;
            self.disconnect(operand.*, edge);
            operand.* = producer;
            self.connect(producer, edge);
        }

        const TermCopy = struct {
            offset: u32,
            translation: std.ArrayList(Id) = .empty,
            redirects: std.AutoHashMapUnmanaged(Id, Id) = .empty,
            inputs: std.ArrayList(Id) = .empty,
            dirty: std.PriorityQueue(Id, void, compare) = .empty,

            fn compare(_: void, left: Id, right: Id) std.math.Order {
                return std.math.order(@intFromEnum(left), @intFromEnum(right));
            }

            fn deinit(self: *TermCopy, allocator: std.mem.Allocator) void {
                self.translation.deinit(allocator);
                self.redirects.deinit(allocator);
                self.inputs.deinit(allocator);
                self.dirty.deinit(allocator);
            }

            fn translate(self: *const TermCopy, id: Id) Id {
                const index = @intFromEnum(id);
                return if (index < 2) id else self.translation.items[index - 2];
            }

            fn root(self: *const TermCopy, original: Id) Id {
                return self.resolve(self.translate(original));
            }

            fn resolve(self: *const TermCopy, local: Id) Id {
                var current = local;
                while (self.redirects.get(current)) |next| current = next;
                return current;
            }

            fn redirect(self: *TermCopy, builder: *Builder, allocator: std.mem.Allocator, local: Id, producer: Id) !void {
                try self.redirects.put(allocator, local, producer);
                while (builder.uses.items[@intFromEnum(local)].first != .none) {
                    const edge = builder.uses.items[@intFromEnum(local)].first;
                    const consumer = edge.consumer();
                    const index = @intFromEnum(consumer);
                    if (!builder.uses.items[index].pending_binding) {
                        const node = builder.effect.nodes.items[index];
                        if (builder.interned.get(node) == consumer) _ = builder.interned.remove(node);
                        try self.dirty.push(allocator, consumer);
                        builder.uses.items[index].pending_binding = true;
                    }
                    builder.replaceOperand(edge, producer);
                }
            }

            // Connect copied inputs before publishing checks and exits.
            fn connectInput(self: *TermCopy, builder: *Builder, allocator: std.mem.Allocator, input: Id, producer: Id) !void {
                const local = self.translate(input);
                std.debug.assert(builder.effect.nodes.items[@intFromEnum(local)] == .input);
                std.debug.assert(@intFromEnum(producer) < self.offset + 2);
                try self.redirect(builder, allocator, local, producer);
            }

            fn connectEntries(self: *TermCopy, builder: *Builder, allocator: std.mem.Allocator, entry: ?[]const Id) !void {
                for (self.inputs.items) |input| {
                    const node = builder.effect.nodes.items[@intFromEnum(input)];
                    const port = node.input;
                    const producer = boundControl(port) orelse if (entry) |versions|
                        versions[port]
                    else
                        continue;
                    try self.redirect(builder, allocator, input, producer);
                }
            }

            fn recordChecks(copy: *const TermCopy, builder: *Builder, allocator: std.mem.Allocator, source: *const EffectSummary, context: struct {
                openings: []const Opening = &.{},
                supplied: bool = false,
                shared: []SharedPopulation = &.{},
                binding: ?[]const u32 = null,
            }) !bool {
                for (source.checks.items) |check| {
                    // The cut already substituted this population. An open
                    // caller has issued its own equation in its coordinates.
                    if (check.use == .supply and context.supplied) continue;
                    var bound = check;
                    bound.operand = try builder.reduceDecisionRoot(allocator, copy.root(check.operand));
                    if (check.other) |other| bound.other = try builder.reduceDecisionRoot(allocator, copy.root(other));
                    // The ordered occupancy requirement activates just
                    // its own selected member. Other arguments may be
                    // guarded out or fail before reaching their demand.
                    const active = Opening.forCheck(context.openings, source, check);
                    if (context.shared.len != 0) {
                        if (check.use == .invalidate) {
                            for (context.shared) |*group| group.witness = .{ null, null };
                        } else if ((check.use == .match_if_present or check.use == .predicate) and check.expected and check.other != null) {
                            const term = source.nodes.items[@intFromEnum(check.operand)];
                            if (term == .input) for (context.shared) |*group|
                                group.observe(context.binding.?[term.input], &bound);
                        }
                    }
                    if (active) |slot| bound.origin = slot.missing;
                    if (!try builder.recordCheck(allocator, bound)) return false;
                    if (active) |slot| if (!try slot.validate(allocator, builder)) return false;
                }
                return true;
            }

            fn indexTerm(self: *TermCopy, builder: *Builder, allocator: std.mem.Allocator, id: Id, normalize: bool) !void {
                var node = builder.effect.nodes.items[@intFromEnum(id)];
                if (node.repeatedView(builder.effect.nodes.items)) |base|
                    return self.redirect(builder, allocator, id, base);
                // Substitution can make every row agree without fixing
                // the binder for any other column (or its remainder).
                if (normalize and node == .draw and !node.draw.tail) {
                    const nodes = builder.effect.nodes.items;
                    const first = nodes[@intFromEnum(node.draw.column)].column;
                    var rest = first[1];
                    while (rest != .no) {
                        const cell = nodes[@intFromEnum(rest)].column;
                        if (cell[0] != first[0]) break;
                        rest = cell[1];
                    } else return self.redirect(builder, allocator, id, first[0]);
                }
                if (node == .select) {
                    const key = predicateKey(builder.effect.ports, node.select);
                    if (normalize) {
                        node.select.value = builder.followDecision(node.select.value, key, true);
                        node.select.fallback = builder.followDecision(node.select.fallback, key, false);
                    }
                    if (node.select.value == node.select.fallback)
                        return self.redirect(builder, allocator, id, node.select.value);
                    builder.replaceOperand(Edge.of(id, 0), node.select.value);
                    builder.replaceOperand(Edge.of(id, 1), node.select.fallback);
                    _ = builder.refreshPredicates(id, key);
                }
                const entry = try builder.interned.getOrPut(allocator, node);
                if (!entry.found_existing) {
                    entry.value_ptr.* = id;
                    return;
                }
                const indexed = entry.value_ptr.*;
                if (@intFromEnum(indexed) < @intFromEnum(id))
                    return self.redirect(builder, allocator, id, indexed);
                // Keep edges pointing backwards even when an unchanged
                // equivalent term was indexed earlier in wall-clock time.
                entry.value_ptr.* = id;
                if (indexed != id) try self.redirect(builder, allocator, indexed, id);
            }

            fn reduce(self: *TermCopy, builder: *Builder, allocator: std.mem.Allocator) !usize {
                var visited: usize = 0;
                while (self.dirty.pop()) |id| {
                    visited += 1;
                    const node = builder.effect.nodes.items[@intFromEnum(id)];
                    if (node == .select) {
                        const select = node.select;
                        const known = if (select.control)
                            if (boundControl(select.read)) |literal| literal == .yes else null
                        else
                            builder.known_alias.relation(aliasRegion(builder.effect.ports, select.read), aliasRegion(builder.effect.ports, select.write), select.relation);
                        if (known) |holds| {
                            try self.redirect(builder, allocator, id, if (holds) select.value else select.fallback);
                            continue;
                        }
                    }
                    try self.indexTerm(builder, allocator, id, true);
                    builder.uses.items[@intFromEnum(id)].pending_binding = false;
                }
                return visited;
            }
        };

        fn stageCopiedTerm(self: *Builder, allocator: std.mem.Allocator, copy: *TermCopy, node: Node, connects: bool, changed: bool, normalize: bool) !Id {
            const id = try self.appendTerm(allocator, node);
            const pending = changed or connects or for (node.operands()) |maybe_producer| {
                if (maybe_producer) |producer| {
                    if (self.uses.items[@intFromEnum(producer)].pending_binding) break true;
                }
            } else false;
            self.uses.items[@intFromEnum(id)].pending_binding = pending;
            if (connects) {
                try copy.inputs.append(allocator, id);
            } else if (pending) {
                try copy.dirty.push(allocator, id);
            } else {
                try copy.indexTerm(self, allocator, id, normalize);
            }
            return id;
        }

        // Substitute a Boolean producer into a control decision. Share the
        // arms and rebuild only decisions in the substituted predicate.
        fn graftControl(self: *Builder, allocator: std.mem.Allocator, copy: *TermCopy, condition: Id, arms: @FieldType(Node, "select")) !Id {
            var results: std.AutoHashMapUnmanaged(Id, Id) = .empty;
            defer results.deinit(allocator);
            var pending: std.ArrayList(Id) = .empty;
            defer pending.deinit(allocator);
            try pending.append(allocator, condition);
            while (pending.items.len != 0) {
                const id = pending.items[pending.items.len - 1];
                var node = self.effect.nodes.items[@intFromEnum(id)];
                const value = switch (node) {
                    .constant => |value| if (value) arms.value else arms.fallback,
                    .input => |port| value: {
                        var select = arms;
                        select.read = port;
                        select.write = port;
                        break :value try self.stageCopiedTerm(allocator, copy, .{ .select = select }, false, true, true);
                    },
                    .select => |*decision| value: {
                        decision.value = results.get(decision.value) orelse {
                            try pending.append(allocator, decision.value);
                            continue;
                        };
                        decision.fallback = results.get(decision.fallback) orelse {
                            try pending.append(allocator, decision.fallback);
                            continue;
                        };
                        break :value try self.stageCopiedTerm(allocator, copy, node, false, true, true);
                    },
                    .draw => |draw| return self.distinguish(draw),
                    .ambient, .dependent, .restricted, .borrowed, .projected, .suspended, .lifetime_root, .interior, .storage_identity, .fresh, .fresh_receipt, .fresh_custody, .vacant_custody, .absent_observation, .absent_receipt, .product, .member, .column => return error.InvalidProperty,
                };
                try results.put(allocator, id, value);
                _ = pending.pop();
            }
            return results.get(condition).?;
        }

        fn readSelectedEntry(self: *Builder, allocator: std.mem.Allocator, source: Selection, selection: StorageSelection.Operation) !Id {
            const coordinates = &self.effect.interface_owner.?.coordinates.?;
            return StorageSelection.readPath(self, allocator, coordinates, self.previous.items, source, selection);
        }

        // An occupied loan names the selected element, with an additional
        // access bound. Keep that bound on reads and writes. Only comparison
        // of locations may look through it.
        fn predicateTarget(self: *const Builder, root: Id, relation: StorageRelation) Id {
            if (relation == .overlap) return self.effect.storageTarget(root, .grant);
            var target = self.effect.storageTarget(root, .contents);
            while (self.effect.nodes.items[@intFromEnum(target)] == .borrowed) {
                const loan = self.effect.nodes.items[@intFromEnum(target)].borrowed;
                target = self.effect.storageTarget(loan.parts[0], .contents);
            }
            return target;
        }

        fn framePlace(self: *const Builder, node: Node) bool {
            return node == .storage_identity and Property.isFramePlace(self.effect.ports[node.storage_identity].region);
        }

        /// Substitute storage terms into an alias predicate. Both operands
        /// follow the same edge when they test the same predicate. Memoize
        /// pairs so sharing in the original decisions survives the graft.
        fn graftStoragePredicate(self: *Builder, allocator: std.mem.Allocator, copy: *TermCopy, left: Id, right: Id, arms: @FieldType(Node, "select")) !Id {
            const Pair = struct { left: Id, right: Id };
            var results: std.AutoHashMapUnmanaged(Pair, Id) = .empty;
            defer results.deinit(allocator);
            var pending: std.ArrayList(Pair) = .empty;
            defer pending.deinit(allocator);
            const root: Pair = .{ .left = left, .right = right };
            try pending.append(allocator, root);
            while (pending.items.len != 0) {
                const pair = pending.items[pending.items.len - 1];
                // Separation obligations concern the protected footprint.
                // A shared holder forbids a split but cannot identify two slots.
                const left_target = self.predicateTarget(pair.left, arms.relation);
                const right_target = self.predicateTarget(pair.right, arms.relation);
                const lhs = self.effect.nodes.items[@intFromEnum(left_target)];
                const rhs = self.effect.nodes.items[@intFromEnum(right_target)];
                const value = value: {
                    if (lhs == .draw or rhs == .draw) {
                        const draw = if (lhs == .draw) lhs.draw else rhs.draw;
                        break :value if (try draw.relation(self, .{ left_target, right_target }, arms.relation)) arms.value else arms.fallback;
                    }
                    if (left_target == right_target) break :value arms.value;
                    if (lhs == .select or rhs == .select) {
                        var decision = if (lhs == .select) lhs.select else rhs.select;
                        const key = predicateKey(self.effect.ports, decision);
                        const yes: Pair = .{
                            .left = self.followDecision(left_target, key, true),
                            .right = self.followDecision(right_target, key, true),
                        };
                        const no: Pair = .{
                            .left = self.followDecision(left_target, key, false),
                            .right = self.followDecision(right_target, key, false),
                        };
                        decision.value = results.get(yes) orelse {
                            try pending.append(allocator, yes);
                            continue;
                        };
                        decision.fallback = results.get(no) orelse {
                            try pending.append(allocator, no);
                            continue;
                        };
                        break :value try self.stageCopiedTerm(allocator, copy, .{ .select = decision }, false, true, true);
                    }
                    // An opaque element cannot be a frame slot. This says
                    // nothing about the identity of two elements (including
                    // two distinct selections), or overlap of their grants.
                    if (arms.relation == .identity and
                        ((lhs == .dependent and self.framePlace(rhs)) or
                            (rhs == .dependent and self.framePlace(lhs)))) break :value arms.fallback;
                    // Forwarding a compound observation preserves its identity.
                    // Overlap between two different paths additionally needs
                    // their layout, which a flat alias predicate cannot express.
                    if (lhs != .storage_identity or rhs != .storage_identity) return error.UnsupportedProjection;
                    var decision = arms;
                    decision.read = lhs.storage_identity;
                    decision.write = rhs.storage_identity;
                    break :value try self.stageCopiedTerm(allocator, copy, .{ .select = decision }, false, true, true);
                };
                try results.put(allocator, pair, value);
                _ = pending.pop();
            }
            return results.get(root).?;
        }

        fn requireSeparate(self: *Builder, allocator: std.mem.Allocator, coordinates: *const Coordinates, operands: [2]Property, relation: StorageRelation, origin: ?DiagnosticId) !bool {
            // A read-only binding may omit a write grant. Route the
            // predicate through the place whenever the interface names it.
            var locations: [2]u32 = undefined;
            for (operands, &locations) |property, *location| {
                if (property.storageKind() == null) return error.InvalidProperty;
                const actual = coordinates.get(property) orelse return error.InvalidInterface;
                location.* = coordinates.get(.{ .region = property.region, .kind = .generation }) orelse actual;
            }
            const condition = if (operands[0].region == operands[1].region)
                Id.no
            else
                try self.intern(allocator, .{ .select = .{
                    .read = locations[0],
                    .write = locations[1],
                    .relation = relation,
                    .value = .no,
                    .fallback = .yes,
                } });
            return self.recordCheck(allocator, .{ .operand = condition, .expected = true, .origin = origin });
        }

        fn requireSeparateBacking(self: *Builder, allocator: std.mem.Allocator, copy: *TermCopy, origins: []const ?Selection, destination: u32, diagnostic: DiagnosticId) !bool {
            var visited: std.AutoHashMapUnmanaged(Property, void) = .empty;
            defer visited.deinit(allocator);
            const backing = try self.intern(allocator, .{ .storage_identity = destination });
            for (origins) |maybe_origin| {
                const source = maybe_origin orelse continue;
                var path = source;
                if (path.nextLoad() == null and (try visited.getOrPut(allocator, source.origin)).found_existing) continue;
                const selected = try self.readSelectedEntry(allocator, source, .containing_storage);
                const collision = try self.graftStoragePredicate(allocator, copy, selected, backing, .{
                    .read = destination,
                    .write = destination,
                    .value = .yes,
                    .fallback = .no,
                });
                _ = try copy.reduce(self, allocator);
                if (!try self.recordCheck(allocator, .{
                    .operand = try self.reduceDecisionRoot(allocator, copy.resolve(collision)),
                    .expected = false,
                    .origin = diagnostic,
                })) return false;
            }
            return true;
        }

        fn boundStorageIdentity(self: *Builder, allocator: std.mem.Allocator, call: CallBinding, binding: []const u32, formal: u32) !Id {
            const port = binding[formal];
            // Authority predicates compare grant holders. A derived
            // observation still has its own identity in every other use.
            if (call.origin(formal)) |origin| {
                if (port >= self.effect.ports.len or !self.effect.ports[port].kind.isGrant())
                    return self.readSelectedEntry(allocator, origin, .identity);
            }
            if (port >= self.effect.ports.len) return error.InvalidInterface;
            return self.intern(allocator, .{ .storage_identity = port });
        }

        const Import = union(enum) {
            live: std.DynamicBitSetUnmanaged,
            // Mutually exclusive arms use one injection per sibling.
            sibling: *const Renaming,
        };

        // Copy the reduced data dependencies with local identities and
        // enqueue predicates affected by the new interface.
        fn copyTerms(self: *Builder, allocator: std.mem.Allocator, source: *const EffectSummary, binding: ?[]const u32, entry: ?[]const Id, projection: ?Import, call: ?CallBinding) !TermCopy {
            const live = if (projection != null and projection.? == .live) projection.?.live else null;
            const aligned = if (projection != null and projection.? == .sibling) projection.?.sibling else null;
            const start = self.effect.nodes.items.len;
            const source_count = source.nodes.items.len;
            const copied_count = if (live) |roots|
                roots.count() - @as(usize, @intFromBool(roots.isSet(0))) - @as(usize, @intFromBool(roots.isSet(1)))
            else
                source_count - 2;
            const size = std.math.add(usize, start, copied_count) catch return error.GraphTooLarge;
            if (size > std.math.maxInt(u32) / 2) return error.GraphTooLarge;
            var copy: TermCopy = .{ .offset = @intCast(start - 2) };
            errdefer copy.deinit(allocator);
            const names = if (call) |context| context.population_names else null;
            if (names) |reserved| self.next_fresh = @max(self.next_fresh, reserved.limit);
            const fresh_offset = self.next_fresh;
            const issued = if (call) |context| try context.issuedReceipt(source) else null;
            try self.effect.nodes.ensureTotalCapacity(allocator, size);
            try self.uses.ensureTotalCapacity(allocator, size);
            try copy.translation.ensureTotalCapacity(allocator, source_count - 2);
            for (source.nodes.items[2..], 2..) |original, index| {
                if (live) |roots| {
                    if (!roots.isSet(index)) {
                        copy.translation.appendAssumeCapacity(.no);
                        continue;
                    }
                }
                var node = original;
                if (node == .draw and self.demand != null) {
                    std.debug.assert(self.draw_base == null or self.draw_base == fresh_offset);
                    self.draw_base = fresh_offset;
                }
                if (issued) |receipt| {
                    if (@intFromEnum(receipt.id) == index) node.fresh_receipt.worker = receipt.worker;
                }
                for (node.operands(), 0..) |maybe_producer, slot| {
                    if (maybe_producer) |producer|
                        node.operandPtr(@intCast(slot)).* = copy.root(producer);
                }
                // Inactive payloads have no location. Substitute the same
                // empty observations as a local choice write. An alias
                // predicate still requiring a target cannot be instantiated.
                if (binding) |coordinates| switch (node) {
                    .input, .storage_identity => |port| if (absentBinding(coordinates[port])) {
                        const value = if (node != .input) Node.absent_observation else switch (source.ports[port].kind) {
                            .generation, .generation_snapshot, .reference_origin => Node.absent_observation,
                            .backing_valid, .authority, .read_authority, .occupancy => Node{ .constant = false },
                            else => return error.UnsupportedBody,
                        };
                        copy.translation.appendAssumeCapacity(try self.intern(allocator, value));
                        continue;
                    },
                    .select => |select| {
                        if (coordinates[select.read] == absent_role or coordinates[select.write] == absent_role) {
                            if (select.control) return error.InvalidInterface;
                            copy.translation.appendAssumeCapacity(select.fallback);
                            continue;
                        }
                        if (coordinates[select.read] == absent_input or coordinates[select.write] == absent_input) return error.UnsupportedBody;
                    },
                    else => {},
                };
                if (call) |options| {
                    const port: ?u32 = switch (node) {
                        .input, .storage_identity => |port| port,
                        else => null,
                    };
                    if (port) |formal| if (options.origin(formal)) |origin| {
                        const value = switch (node) {
                            // Suspending a grant does not exercise it through
                            // the view. Preserve even a previously suspended grant.
                            .input => if (source.ports[formal].kind == .authority and
                                binding.?[formal] < self.effect.ports.len and
                                try source.onlySuspendsWrite(allocator, formal))
                                try self.callEntry(allocator, binding.?[formal])
                            else
                                try self.readSelectedEntry(allocator, origin, .{ .read = source.ports[formal].kind }),
                            .storage_identity => try self.readSelectedEntry(allocator, origin, .identity),
                            else => return error.UnsupportedBody,
                        };
                        copy.translation.appendAssumeCapacity(value);
                        continue;
                    };
                    if (node == .select and !node.select.control and
                        (options.origin(node.select.read) != null or options.origin(node.select.write) != null))
                    {
                        const select = node.select;
                        const left = try self.boundStorageIdentity(allocator, options, binding.?, select.read);
                        const right = try self.boundStorageIdentity(allocator, options, binding.?, select.write);
                        copy.translation.appendAssumeCapacity(try self.graftStoragePredicate(allocator, &copy, left, right, select));
                        continue;
                    }
                }
                var changed = false;
                switch (node) {
                    .storage_identity => |*port| if (binding) |coordinates| {
                        port.* = coordinates[port.*];
                    },
                    .input => |port| {
                        if (call) |options| {
                            if (port >= options.input_count and source.ports[port].kind.isReceipt()) {
                                // A result slot belongs to the callee until return.
                                // Its caller destination is checked at publication.
                                node = .absent_receipt;
                            }
                        }
                        if (node == .input) {
                            if (binding) |coordinates| node.input = coordinates[port];
                        }
                    },
                    .select => |*select| {
                        const before = predicateKey(source.ports, select.*);
                        if (binding) |coordinates| {
                            select.read = coordinates[select.read];
                            select.write = coordinates[select.write];
                        }
                        if (select.control and boundControl(select.read) == null) {
                            if (entry) |versions| {
                                const condition = versions[select.read];
                                const control = self.effect.nodes.items[@intFromEnum(condition)];
                                select.read = switch (control) {
                                    .input => |port| port,
                                    .constant => |value| literalControlBinding(value),
                                    .select => {
                                        const id = try self.graftControl(allocator, &copy, condition, select.*);
                                        copy.translation.appendAssumeCapacity(id);
                                        continue;
                                    },
                                    .draw => |draw| return self.distinguish(draw),
                                    .ambient, .dependent, .restricted, .borrowed, .projected, .suspended, .lifetime_root, .interior, .storage_identity, .fresh, .fresh_receipt, .fresh_custody, .vacant_custody, .absent_observation, .absent_receipt, .product, .member, .column => return error.InvalidProperty,
                                };
                                select.write = select.read;
                            }
                        }
                        changed = before != predicateKey(self.effect.ports, select.*) or
                            (select.control and boundControl(select.read) != null) or
                            (!select.control and self.known_alias.relation(aliasRegion(self.effect.ports, select.read), aliasRegion(self.effect.ports, select.write), select.relation) != null);
                    },
                    else => {},
                }
                if (node.identityName()) |name| {
                    const shared = if (aligned) |siblings| siblings.reuse(name.*, fresh_offset) else null;
                    const base = if (names != null and node != .draw) names.?.base else fresh_offset;
                    name.* = shared orelse std.math.add(u32, name.*, base) catch return error.GraphTooLarge;
                    const next = std.math.add(u32, name.*, 1) catch return error.GraphTooLarge;
                    self.next_fresh = @max(self.next_fresh, next);
                }
                const connects = node == .input and (entry != null or boundControl(node.input) != null);
                const id = try self.stageCopiedTerm(allocator, &copy, node, connects, changed, source.owner == null);
                copy.translation.appendAssumeCapacity(id);
            }
            return copy;
        }

        /// A producer reached through a selected arm already knows the
        /// outcome of that same predicate. Follow only the affected edge.
        fn followDecision(self: *const Builder, root: Id, key: u66, selected: bool) Id {
            var current = root;
            while (true) {
                const producer = self.effect.nodes.items[@intFromEnum(current)];
                if (producer != .select or predicateKey(self.effect.ports, producer.select) != key)
                    return current;
                current = if (selected) producer.select.value else producer.select.fallback;
            }
        }

        // Specialize one arm under its incoming decision. Reuse a term
        // verbatim when neither of its children changes under the assumption.
        fn restrictDecision(self: *Builder, allocator: std.mem.Allocator, root: Id, key: u66, selected: bool) !Id {
            // Collisions can cause extra visits, but a missing bit certifies
            // that the subtree contains no occurrence of the predicate.
            const bit = predicateBit(key);
            if (self.predicateMask(root) & bit == 0) return root;
            const Frame = struct { id: Id, children: u2 = 0 };
            var pending: std.ArrayList(Frame) = .empty;
            defer pending.deinit(allocator);
            var results: std.AutoHashMapUnmanaged(Id, Id) = .empty;
            defer results.deinit(allocator);
            try pending.append(allocator, .{ .id = root });
            while (pending.items.len != 0) {
                const frame = &pending.items[pending.items.len - 1];
                const id = frame.id;
                if (results.contains(id)) {
                    _ = pending.pop();
                    continue;
                }
                const node = self.effect.nodes.items[@intFromEnum(id)];
                if (node != .select or self.predicateMask(id) & bit == 0) {
                    try results.put(allocator, id, id);
                    _ = pending.pop();
                    continue;
                }
                const select = node.select;
                if (predicateKey(self.effect.ports, select) == key) {
                    const child = if (selected) select.value else select.fallback;
                    if (results.get(child)) |result| {
                        try results.put(allocator, id, result);
                        _ = pending.pop();
                    } else {
                        try pending.append(allocator, .{ .id = child });
                    }
                    continue;
                }
                const children = [_]Id{ select.value, select.fallback };
                if (frame.children < children.len) {
                    const child = children[frame.children];
                    frame.children += 1;
                    if (!results.contains(child)) try pending.append(allocator, .{ .id = child });
                    continue;
                }
                var reduced = node;
                reduced.select.value = results.get(select.value).?;
                reduced.select.fallback = results.get(select.fallback).?;
                const result = if (std.meta.eql(node, reduced)) id else try self.intern(allocator, reduced);
                try results.put(allocator, id, result);
                _ = pending.pop();
            }
            return results.get(root).?;
        }

        fn reduceDecisionRoot(self: *Builder, allocator: std.mem.Allocator, root: Id) !Id {
            const node = self.effect.nodes.items[@intFromEnum(root)];
            if (node != .select) return root;
            var reduced = node;
            const key = predicateKey(self.effect.ports, node.select);
            reduced.select.value = try self.restrictDecision(allocator, node.select.value, key, true);
            reduced.select.fallback = try self.restrictDecision(allocator, node.select.fallback, key, false);
            return if (std.meta.eql(node, reduced)) root else self.intern(allocator, reduced);
        }

        fn sealTerminal(self: *Builder, allocator: std.mem.Allocator) !EffectSummary {
            self.effect.has_normal_exit = false;
            return self.seal(allocator);
        }

        // Shared readers can finish in either order. Remove only matching
        // layers and keep the original grant and any other readers. The
        // same transformation distributes over conditional aliases.
        const Resume = struct {
            token: Id,
            until: elementary.LoanEnd,

            fn descend(_: @This(), node: Node) bool {
                return node == .select or node == .suspended;
            }

            fn map(self: @This(), builder: *Builder, allocator: std.mem.Allocator, node: Node) !Id {
                if (node == .suspended and node.suspended.until == self.until and
                    node.suspended.parts[1] == self.token) return node.suspended.parts[0];
                return builder.intern(allocator, node);
            }
        };

        // A release can be bound to a concrete suspension here or much
        // later when a caller supplies its grant. Only preceding returns
        // can affect this use. The normal exit sees the entire sequence.
        fn reachingGrant(self: *Builder, allocator: std.mem.Allocator, value: Id) !Id {
            if (!self.returns_grants) return value;
            var current = value;
            const initial = self.effect.nodes.items[@intFromEnum(current)];
            if (initial != .select and initial != .suspended) return current;
            var resolved: std.AutoHashMapUnmanaged(Id, Id) = .empty;
            defer resolved.deinit(allocator);
            for (self.effect.checks.items) |root| {
                const until = root.use.suspension() orelse continue;
                const token = self.followKnownDecision(root.operand);
                if (self.effect.nodes.items[@intFromEnum(token)] == .absent_receipt) continue;
                resolved.clearRetainingCapacity();
                current = try mapTerms(self, allocator, current, Resume{ .token = token, .until = until }, &resolved);
            }
            return current;
        }

        fn projectReturns(self: *Builder) void {
            var kept: usize = 0;
            for (self.effect.checks.items) |root| {
                if (root.use.suspension() != null) {
                    const id = self.followKnownDecision(root.operand);
                    const value = self.effect.nodes.items[@intFromEnum(id)];
                    if (value == .fresh_receipt or value == .absent_receipt) continue;
                    // An input names obligations in the caller's frame.
                    // Expose the return even if this frame mentions none.
                    // A later check can still depend on it before divergence.
                    self.effect.checks_only = false;
                }
                self.effect.checks.items[kept] = root;
                kept += 1;
            }
            self.effect.checks.shrinkRetainingCapacity(kept);
        }

        fn seal(self: *Builder, allocator: std.mem.Allocator) !EffectSummary {
            try self.flush(allocator);
            if (self.returns_grants) self.projectReturns();
            // A terminal path can still invalidate a hidden observation.
            // Silent guards after the last observable effect are irrelevant.
            if (!self.effect.has_normal_exit) {
                // Preparing a cut does not demand it. A guard or an
                // earlier violation can make the consuming check unreachable.
                var kept: usize = 0;
                for (self.effect.checks.items) |check| {
                    if (check.use == .supply and !self.effect.requiresValue(self.effect.nodes.items[@intFromEnum(check.operand)].input)) continue;
                    self.effect.checks.items[kept] = check;
                    kept += 1;
                }
                self.effect.checks.shrinkRetainingCapacity(kept);
                while (self.effect.checks.getLastOrNull()) |last| {
                    if (last.origin != null or last.use == .invalidate) break;
                    _ = self.effect.checks.pop();
                }
            }
            const checks = self.effect.checks.items;
            if (!self.effect.has_normal_exit and checks.len != 0) terminal: {
                const origin = checks[0].origin orelse break :terminal;
                const last = checks[checks.len - 1];
                if (last.other != null or
                    last.operand != (if (last.expected) Id.no else Id.yes)) break :terminal;
                for (checks[1..]) |check| {
                    if (check.origin != origin) break :terminal;
                }
                // A definite last failure with the same diagnostic as
                // every earlier check makes those checks unobservable.
                checks[0] = .{ .operand = .no, .expected = true, .origin = origin };
                self.effect.checks.shrinkAndFree(allocator, 1);
            }
            if (self.effect.has_draws) {
                for (self.effect.outputs.items, 0..) |*root, i| {
                    if (self.effect.ports[i].kind == .remainder)
                        root.* = try Draw.rejoin(self, allocator, root.*);
                }
            }
            try self.collect(allocator);
            if (self.effect.has_draws) {
                self.effect.has_draws = false;
                const nodes = self.effect.nodes.items;
                for (nodes) |term| {
                    if (term == .draw) self.effect.has_draws = true;
                    for (term.operands()) |part| if (part) |id| {
                        const child = nodes[@intFromEnum(id)];
                        if (child == .draw) return self.distinguish(child.draw);
                    };
                }
                // A transported value and a predicate can share a binder
                // across a return. A physical update still needs a target.
                for (self.effect.outputs.items, 0..) |id, i| {
                    const draw = self.drawOperand(id, null) orelse continue;
                    switch (self.effect.ports[i].kind) {
                        .remainder => if (!draw.tail) return error.InvalidInterface,
                        .variant_tag, .occupancy, .custody, .value_occupied, .value_custody, .reference_origin, .generation_snapshot, .backing_valid, .local_control => if (draw.tail) return error.InvalidInterface,
                        else => return self.distinguish(draw),
                    }
                }
            }
            return self.effect.seal(allocator);
        }

        fn detachDeadNode(self: *Builder, index: usize) void {
            std.debug.assert(self.uses.items[index].empty());
            self.dequeueUnreferenced(@enumFromInt(index));
            const node = self.effect.nodes.items[index];
            for (node.operands(), 0..) |maybe_producer, slot| {
                if (maybe_producer) |producer|
                    self.disconnect(producer, Edge.of(@enumFromInt(index), @intCast(slot)));
            }
        }

        // Only final roots keep producers alive. Between cuts the same
        // version may have many readers, but none can reclaim any term.
        fn collect(self: *Builder, allocator: std.mem.Allocator) !void {
            for (self.effect.outputs.items) |id| self.pin(id);
            for (self.effect.checks.items) |check| {
                self.pin(check.operand);
                if (check.other) |other| self.pin(other);
            }
            const original_len = self.effect.nodes.items.len;
            var live_len = original_len;
            // Nodes follow their producers. Removing an unused tail node
            // can release its producers without consulting the other roots.
            while (self.unreferenced != .no and live_len > 2 and
                self.uses.items[live_len - 1].empty())
            {
                live_len -= 1;
                self.detachDeadNode(live_len);
            }
            if (self.unreferenced != .no) return self.compact(allocator);
            if (live_len != original_len) {
                try self.effect.nodes.shrinkAndFreePrecise(allocator, live_len);
                self.uses.shrinkRetainingCapacity(live_len);
            }
        }

        fn packedId(self: *const Builder, id: Id) Id {
            if (@intFromEnum(id) < 2) return id;
            return self.uses.items[@intFromEnum(id)].root;
        }

        fn compact(self: *Builder, allocator: std.mem.Allocator) !void {
            const nodes = self.effect.nodes.items;
            // Disconnecting a dead consumer can enqueue its producers.
            // Live nodes need no visit until their indices are packed.
            while (self.unreferenced != .no)
                self.detachDeadNode(@intFromEnum(self.unreferenced));

            // Reuse the root marks for the forwarding map.
            var live_len: usize = 2;
            for (nodes[2..], 2..) |original, old| {
                const uses = &self.uses.items[old];
                if (uses.empty()) continue;
                var node = original;
                for (node.operands(), 0..) |maybe_producer, slot| {
                    if (maybe_producer) |producer|
                        node.operandPtr(@intCast(slot)).* = self.packedId(producer);
                }
                nodes[live_len] = node;
                uses.root = @enumFromInt(live_len);
                live_len += 1;
            }
            for (self.effect.checks.items) |*check| {
                check.operand = self.packedId(check.operand);
                if (check.other) |other| check.other = self.packedId(other);
            }
            for (self.effect.outputs.items) |*output| output.* = self.packedId(output.*);
            try self.effect.nodes.shrinkAndFreePrecise(allocator, live_len);
        }

        fn callEntry(self: *Builder, allocator: std.mem.Allocator, port: u32) !Id {
            if (self.previous.items.len != 0) return self.previous.items[port];
            return self.intern(allocator, .{ .input = port });
        }

        fn requireVacantStorage(self: *Builder, allocator: std.mem.Allocator, backing: Id, occupancy: Id, custody: Id, diagnostic: DiagnosticId) !bool {
            for ([_]Id{ backing, occupancy }) |term| {
                if (!try self.recordCheck(allocator, .{
                    .operand = term,
                    .expected = false,
                    .origin = diagnostic,
                })) return false;
            }
            return self.recordCheck(allocator, .{
                .operand = custody,
                .other = try self.intern(allocator, .vacant_custody),
                .expected = true,
                .origin = diagnostic,
            });
        }

        fn openStorage(self: *Builder, allocator: std.mem.Allocator, coordinates: *const Coordinates, region: u32, writable: bool) !void {
            const generation = coordinates.get(.{ .region = region, .kind = .generation }) orelse return error.InvalidInterface;
            try self.write(allocator, generation, .generation, try self.fresh(allocator));
            if (coordinates.get(.{ .region = region, .kind = .shared })) |mode|
                try self.write(allocator, mode, .shared, .no);
            const kinds = [_]Property.Kind{ .authority, .read_authority, .backing_valid };
            for (kinds, [_]bool{ writable, true, true }) |kind, value| {
                const port = coordinates.get(.{ .region = region, .kind = kind }) orelse return error.InvalidInterface;
                try self.write(allocator, port, kind, if (value) .yes else .no);
            }
        }

        // Take the contents of a selection and project private places
        // on each arm. The guard of a mixed selection stays in the DAG.
        const OuterPlace = struct {
            fn descend(_: @This(), node: Node) bool {
                return node == .select or TargetRole.contents.parent(node) != null;
            }

            fn map(_: @This(), builder: *Builder, allocator: std.mem.Allocator, node: Node) !Id {
                if (TargetRole.contents.parent(node)) |target| return target;
                return builder.intern(allocator, if (builder.framePlace(node)) .absent_observation else node);
            }
        };

        // The lifetime footprint follows the same substitution as an
        // observation. Repeated renewals need one root per entry place.
        fn invalidate(self: *Builder, allocator: std.mem.Allocator, identity: Id) !void {
            var place = self.effect.storageTarget(self.followKnownDecision(identity), .contents);
            const node = self.effect.nodes.items[@intFromEnum(place)];
            if (node == .absent_observation) return;
            if (self.lifetimes) |frame| {
                var changes: LifetimeSupport = .{};
                defer changes.deinit(allocator);
                try changes.add(allocator, place);
                while (try changes.next(allocator, self, .contents)) |target| switch (target) {
                    .absent_observation => {},
                    .storage_identity => |port| try frame.protect(self, allocator, self.effect.ports[port].region),
                    else => try frame.protect(self, allocator, null),
                };
            }
            if (self.framePlace(node)) return;
            if (node == .select) {
                var resolved: std.AutoHashMapUnmanaged(Id, Id) = .empty;
                defer resolved.deinit(allocator);
                place = try mapTerms(self, allocator, place, OuterPlace{}, &resolved);
            }
            if (self.effect.nodes.items[@intFromEnum(place)] == .absent_observation) return;
            for (self.effect.checks.items) |check| {
                if (check.use == .invalidate and check.operand == place) return;
            }
            try self.appendCheck(allocator, .{ .operand = place, .use = .invalidate, .expected = true, .origin = null });
        }

        // A destructive update names the place, regardless of which
        // physical property first carried the change. Detached snapshots
        // and addressless values have no such place. This also covers both
        // endpoints of a custody move whose normal exits never survive.
        fn changedPlace(self: *Builder, allocator: std.mem.Allocator, port: u32, kind: Property.Kind, storage: ?Property.Kind, value: Id) !?u32 {
            if (storage == .generation) return port;
            if (storage != .custody and !(value != .yes and (storage == .occupancy or kind == .backing_valid))) return null;
            const region = self.effect.ports[port].region;
            const index = try self.effect.portIndex(allocator, &self.scratch_index);
            if (kind == .value_custody)
                return index.get(.{ .region = region, .kind = .value_generation }) orelse port;
            return index.get(.{ .region = region, .kind = .generation });
        }

        fn write(self: *Builder, allocator: std.mem.Allocator, port: u32, kind: Property.Kind, value: Id) !void {
            const storage = if (kind.followsStorageAlias()) kind else self.effect.ports[port].storageKind();
            if (try self.changedPlace(allocator, port, kind, storage, value)) |place| {
                if (self.lifetimes != null or !Property.isFramePlace(self.effect.ports[place].region))
                    try self.invalidate(allocator, try self.intern(allocator, .{ .storage_identity = place }));
            }
            const order = self.write_order.getPtr(storage orelse kind);
            const entry = try self.writes.getOrPut(allocator, port);
            if (entry.found_existing) {
                const old = entry.value_ptr.*;
                if (old.previous) |previous| self.writes.getPtr(previous).?.next = old.next else order.first = old.next;
                if (old.next) |next| self.writes.getPtr(next).?.previous = old.previous else order.last = old.previous;
            }
            // Order independent definitions by interface coordinate. Only the
            // pending memory frontier moves. Previously read terms and checks
            // already capture their own versions. An unknown alias is a barrier.
            var previous = order.last;
            var next: ?u32 = null;
            if (storage != null and self.known_alias.separated.count() != 0) {
                const ports = self.effect.ports;
                while (previous) |prior| {
                    if (prior < port or self.known_alias.get(aliasRegion(ports, prior), aliasRegion(ports, port)) != false) break;
                    next = prior;
                    previous = self.writes.get(prior).?.previous;
                }
            }
            entry.value_ptr.* = .{ .value = value, .previous = previous, .next = next };
            if (previous) |p| self.writes.getPtr(p).?.next = port else order.first = port;
            if (next) |n| self.writes.getPtr(n).?.previous = port else order.last = port;
        }

        fn read(self: *Builder, allocator: std.mem.Allocator, port: u32, ports: []const Property) !Id {
            return self.readFrom(allocator, port, ports, if (self.previous.items.len != 0) self.previous.items[port] else null);
        }

        fn readFrom(self: *Builder, allocator: std.mem.Allocator, port: u32, ports: []const Property, base: ?Id) !Id {
            const property = ports[port];
            const storage = property.storageKind() orelse
                return if (self.writes.get(port)) |entry| entry.value else base orelse try self.intern(allocator, .{ .input = port });
            const order = self.write_order.get(storage);
            var direct = self.writes.get(port);
            // An established alias can hide the entire earlier write prefix.
            if (self.known_alias.classes.parents.count() != 0) {
                var cursor = order.last;
                while (cursor) |write_port| {
                    if (write_port == port) break;
                    const entry = self.writes.get(write_port).?;
                    if (self.known_alias.get(property.region, ports[write_port].region) == true) {
                        direct = entry;
                        break;
                    }
                    cursor = entry.previous;
                }
            }
            var candidate = if (direct) |write_entry| write_entry.next else order.first;
            var value = if (direct) |write_entry| write_entry.value else base orelse try self.intern(allocator, .{ .input = port });
            while (candidate) |write_port| {
                const write_entry = self.writes.get(write_port).?;
                candidate = write_entry.next;
                if (self.known_alias.get(property.region, ports[write_port].region) == false) continue;
                if (value == write_entry.value) continue;
                value = try self.intern(allocator, .{ .select = .{
                    .read = port,
                    .write = write_port,
                    .value = write_entry.value,
                    .fallback = value,
                } });
            }
            return value;
        }
    };

    // A shared summary retains its original allocator until the last release.
    const Owner = struct {
        allocator: std.mem.Allocator,
        references: usize = 1,
    };

    const RootOwner = struct {
        lifetime: Owner,
        hash: ?u64 = null,
    };

    const GraphOwner = struct {
        owner: Owner,
    };

    const Coordinates = std.AutoHashMapUnmanaged(Property, u32);
    const InterfaceOwner = struct {
        lifetime: Owner,
        coordinates: ?Coordinates = null,
    };

    ports: []const Property = &.{},
    nodes: std.ArrayList(Node) = .empty,
    checks: std.ArrayList(Check) = .empty,
    outputs: std.ArrayList(Id) = .empty,
    owner: ?*RootOwner = null,
    graph_owner: ?*GraphOwner = null,
    exit_owner: ?*Owner = null,
    interface_owner: ?*InterfaceOwner = null,
    has_normal_exit: bool = true,
    identity: bool = false,
    checks_only: bool = false,
    boolean_interface: bool = true,
    has_draws: bool = false,

    fn initWithInterface(allocator: std.mem.Allocator, ports: []const Property, prefix: ?*const EffectSummary) !EffectSummary {
        if (prefix) |prior| {
            if (prior.interface_owner) |owner| {
                owner.lifetime.references += 1;
                return .{ .ports = prior.ports, .interface_owner = owner };
            }
        }
        return .{ .ports = try allocator.dupe(Property, ports) };
    }

    fn seal(self: *EffectSummary, allocator: std.mem.Allocator) !EffectSummary {
        if (self.graph_owner == null) {
            self.graph_owner = try allocator.create(GraphOwner);
            self.graph_owner.?.* = .{ .owner = .{ .allocator = allocator } };
        }
        if (self.interface_owner == null and self.ports.len != 0) {
            self.interface_owner = try allocator.create(InterfaceOwner);
            self.interface_owner.?.* = .{ .lifetime = .{ .allocator = allocator } };
        }
        if (self.exit_owner == null and self.outputs.capacity != 0) {
            self.exit_owner = try allocator.create(Owner);
            self.exit_owner.?.* = .{ .allocator = allocator };
        }
        try self.sealRoots(allocator);
        for (self.ports) |port| {
            if (!port.kind.isBoolean()) {
                self.boolean_interface = false;
                break;
            }
        }
        self.identity = self.checks.items.len == 0 and self.has_normal_exit and self.outputs.items.len == self.ports.len;
        if (self.identity) for (self.outputs.items, 0..) |id, port| {
            switch (self.nodes.items[@intFromEnum(id)]) {
                .input => |input| if (input == port) continue,
                else => {},
            }
            self.identity = false;
            break;
        };
        return self.*;
    }

    fn sealRoots(self: *EffectSummary, allocator: std.mem.Allocator) !void {
        self.owner = try allocator.create(RootOwner);
        self.owner.?.* = .{ .lifetime = .{ .allocator = allocator } };
    }

    pub fn hasExclusiveRoots(self: *const EffectSummary) bool {
        return self.owner != null and self.owner.?.lifetime.references == 1;
    }

    pub fn share(self: *const EffectSummary) EffectSummary {
        self.owner.?.lifetime.references += 1;
        return self.*;
    }

    pub fn setDiagnosticOrigin(self: *EffectSummary, index: usize, origin: DiagnosticId) void {
        std.debug.assert(self.hasExclusiveRoots());
        self.checks.items[index].origin = origin;
        self.owner.?.hash = null;
    }

    pub fn bindDiagnostics(self: *const EffectSummary, allocator: std.mem.Allocator, binding: DiagnosticBinding) !EffectSummary {
        if (self.checks.items.len == 0) return self.share();
        const graph = self.graph_owner.?;
        var result = self.*;
        result.owner = null;
        result.checks = .empty;
        graph.owner.references += 1;
        if (result.interface_owner) |interface| interface.lifetime.references += 1;
        if (result.exit_owner) |exit| exit.references += 1;
        errdefer result.deinit(allocator);
        try result.checks.appendSlice(allocator, self.checks.items);
        for (result.checks.items) |*check| {
            if (check.origin) |origin| check.origin = try binding.resolve(binding.context, allocator, origin);
        }
        try result.sealRoots(allocator);
        return result;
    }

    pub fn deinit(self: *EffectSummary, allocator: std.mem.Allocator) void {
        const storage_allocator = if (self.owner) |owner| blk: {
            owner.lifetime.references -= 1;
            if (owner.lifetime.references != 0) return;
            const original = owner.lifetime.allocator;
            original.destroy(owner);
            break :blk original;
        } else allocator;
        if (self.graph_owner) |graph| {
            graph.owner.references -= 1;
            if (graph.owner.references == 0) {
                const gpa = graph.owner.allocator;
                self.nodes.deinit(gpa);
                gpa.destroy(graph);
            }
        } else {
            self.nodes.deinit(storage_allocator);
        }
        if (self.interface_owner) |interface| {
            interface.lifetime.references -= 1;
            if (interface.lifetime.references == 0) {
                const gpa = interface.lifetime.allocator;
                self.releaseInstructionIndex();
                gpa.free(self.ports);
                gpa.destroy(interface);
            }
        } else {
            storage_allocator.free(self.ports);
        }
        self.checks.deinit(storage_allocator);
        if (self.exit_owner) |exit| {
            exit.references -= 1;
            if (exit.references == 0) {
                self.outputs.deinit(exit.allocator);
                exit.allocator.destroy(exit);
            }
        } else {
            self.outputs.deinit(storage_allocator);
        }
    }

    pub fn publishIdentity(allocator: std.mem.Allocator, ports: []const Property) !EffectSummary {
        var stream: elementary.Instruction.Cursor = .{ .remaining = &.{} };
        return publishInstructions(allocator, ports, &stream);
    }

    fn publish(allocator: std.mem.Allocator, block: *const InstructionList, ports: []const Property) !EffectSummary {
        return publishBlock(allocator, block, ports, null);
    }

    fn publishBlock(allocator: std.mem.Allocator, block: *const InstructionList, ports: []const Property, guard_operation: ?usize) !EffectSummary {
        if (guard_operation) |index| {
            if (index >= block.operations.items.len or block.operations.items[index].diagnostic == null)
                return error.InvalidGuard;
        }
        var stream: InstructionList.Stream = .{ .instructions = block.operations.items, .guard = guard_operation };
        return publishInstructions(allocator, ports, &stream);
    }

    pub fn publishInstructions(allocator: std.mem.Allocator, ports: []const Property, instructions: anytype) !EffectSummary {
        return publishStream(allocator, ports, null, null, instructions);
    }

    /// Build a new effect in a published coordinate system. The interface
    /// stays alive independently of either effect's terms and checks.
    pub fn publishOnInterface(self: *const EffectSummary, allocator: std.mem.Allocator, instructions: anytype) !EffectSummary {
        return publishStream(allocator, self.ports, self, null, instructions);
    }

    pub fn releaseInstructionIndex(self: *const EffectSummary) void {
        const owner = self.interface_owner orelse return;
        if (owner.coordinates) |*coordinates| {
            coordinates.deinit(owner.lifetime.allocator);
            owner.coordinates = null;
        }
    }

    fn portIndex(self: *const EffectSummary, allocator: std.mem.Allocator, scratch: *?Coordinates) !*const Coordinates {
        if (self.interface_owner) |owner| {
            if (owner.coordinates == null) owner.coordinates = try indexPorts(owner.lifetime.allocator, self.ports);
            return &owner.coordinates.?;
        }
        if (scratch.* == null) scratch.* = try indexPorts(allocator, self.ports);
        return &scratch.*.?;
    }

    fn indexPorts(allocator: std.mem.Allocator, ports: []const Property) !Coordinates {
        var coordinates: Coordinates = .empty;
        errdefer coordinates.deinit(allocator);
        for (ports, 0..) |property, index| {
            const entry = try coordinates.getOrPut(allocator, property);
            if (entry.found_existing) return error.InvalidInterface;
            entry.value_ptr.* = std.math.cast(u32, index) orelse return error.GraphTooLarge;
        }
        return coordinates;
    }

    // Hold new DAG roots until every sibling copy or grant has read
    // the same pre-state. No extra interface coordinates survive.
    const ParallelCopy = struct {
        const Update = struct { port: u32, kind: Property.Kind, value: Id };
        pending: std.ArrayList(Update) = .empty,

        fn write(self: *@This(), allocator: std.mem.Allocator, builder: *Builder, parallel: bool, port: u32, kind: Property.Kind, value: Id) !void {
            if (!parallel) return builder.write(allocator, port, kind, value);
            try self.pending.append(allocator, .{ .port = port, .kind = kind, .value = value });
        }

        fn commit(self: *@This(), allocator: std.mem.Allocator, builder: *Builder) !void {
            for (self.pending.items) |update| try builder.write(allocator, update.port, update.kind, update.value);
            self.pending.clearRetainingCapacity();
        }
    };

    fn publishStream(allocator: std.mem.Allocator, ports: []const Property, interface: ?*const EffectSummary, prefix: ?*const EffectSummary, instructions: anytype) !EffectSummary {
        if (prefix) |prior| if (!prior.has_normal_exit) return prior.share();
        var builder = try Builder.init(allocator, ports, interface);
        errdefer builder.effect.deinit(allocator);
        defer builder.deinitScratch(allocator);
        builder.effect.checks_only = true;
        if (prefix) |prior| try builder.openPrefix(allocator, prior);
        try builder.extend(allocator, instructions);
        return builder.seal(allocator);
    }

    // A private branch is one draw from two rows. A closed
    // population permits several draws without replacement. Rank r
    // projects one column, or denotes the suffix starting at r. A column
    // with identical entries needs no selector. Distinct ranks exclude
    // the same occurrence, not the same captured storage.
    const Draw = struct {
        name: u32,
        rank: u32,
        column: Id,
        tail: bool = false,

        fn list(builder: *Builder, allocator: std.mem.Allocator, items: []const Id, comptime kind: enum { member, column }) !Id {
            var tail = Id.no;
            var i = items.len;
            while (i > 0) {
                i -= 1;
                tail = try builder.intern(allocator, @unionInit(Node, @tagName(kind), [2]Id{ items[i], tail }));
            }
            return tail;
        }

        fn project(builder: *Builder, allocator: std.mem.Allocator, name: u32, rank: u32, values: []const Id) !Id {
            if (values.len <= rank) return error.InvalidInterface;
            if (std.mem.allEqual(Id, values, values[0])) return values[0];
            return builder.intern(allocator, .{ .draw = .{
                .name = name,
                .rank = rank,
                .column = try list(builder, allocator, values, .column),
            } });
        }

        // Reunite an unchanged tuple and its complement. Compare complete
        // products, including custody and observations. The
        // original population is independent of the selected occurrence,
        // even if another root still observes that selection. Never reuse
        // its permutation for a subsequent opening of the full population.
        fn rejoin(builder: *Builder, allocator: std.mem.Allocator, root: Id) !Id {
            const nodes = builder.effect.nodes.items;
            const head = nodes[@intFromEnum(root)];
            if (head != .member) return root;
            const tail = nodes[@intFromEnum(head.member[1])];
            if (tail != .draw or !tail.draw.tail or tail.draw.rank != 1) return root;

            var width: usize = 0;
            var product = nodes[@intFromEnum(tail.draw.column)].column[0];
            while (product != .no) : (width += 1) product = nodes[@intFromEnum(product)].product.parts[1];

            // Reproject with the original name. Interning compares every
            // field under that binder, without an inverse matching rule.
            var original = tail.draw;
            original.rank = 0;
            const source = try builder.intern(allocator, .{ .draw = original });
            if ((try split(builder, allocator, source, width)).selected != head.member[0]) return root;
            var result = Id.no;
            var column = original.column;
            while (column != .no) {
                const entry = builder.effect.nodes.items[@intFromEnum(column)].column;
                result = try builder.intern(allocator, .{ .member = .{ entry[0], result } });
                column = entry[1];
            }
            return result;
        }

        // Fix just one slot of the permutation. Every other projection
        // loses the same row, including the unselected suffix. No future
        // assignment of those slots is made here.
        fn bind(self: Draw, allocator: std.mem.Allocator, graph: *const EffectSummary, index: usize) !EffectSummary {
            var builder = try Builder.init(allocator, graph.ports, graph);
            defer builder.deinit(allocator);
            var copy = try builder.copyTerms(allocator, graph, null, null, null, null);
            defer copy.deinit(allocator);
            _ = try copy.reduce(&builder, allocator);
            // Sealed draws have only root consumers. Change the mapping
            // once for both ordered checks and normal outputs.
            var remaining: std.ArrayList(Id) = .empty;
            defer remaining.deinit(allocator);
            var found = false;
            for (graph.nodes.items[2..], copy.translation.items) |original, *output| {
                if (original != .draw or original.draw.name != self.name) continue;
                const node = builder.effect.nodes.items[@intFromEnum(copy.resolve(output.*))];
                found = true;
                var d = node.draw;
                remaining.clearRetainingCapacity();
                var col = d.column;
                var chosen: ?Id = null;
                while (col != .no) {
                    const cell = builder.effect.nodes.items[@intFromEnum(col)].column;
                    if (remaining.items.len == index and chosen == null)
                        chosen = cell[0]
                    else
                        try remaining.append(allocator, cell[0]);
                    col = cell[1];
                }
                if (chosen == null) return error.InvalidInterface;
                if (!d.tail and d.rank == self.rank) {
                    output.* = chosen.?;
                    continue;
                }
                if (d.rank > self.rank) d.rank -= 1 else if (d.tail) return error.InvalidInterface;
                if (d.tail and d.rank == 0) {
                    output.* = try list(&builder, allocator, remaining.items, .member);
                } else if (d.tail) {
                    d.column = try list(&builder, allocator, remaining.items, .column);
                    output.* = try builder.intern(allocator, .{ .draw = d });
                } else output.* = try project(&builder, allocator, d.name, d.rank, remaining.items);
            }
            if (!found) return error.InvalidInterface;
            if (try copy.recordChecks(&builder, allocator, graph, .{}) and graph.has_normal_exit) {
                builder.effect.checks_only = graph.checks_only;
                for (graph.outputs.items) |id| try builder.effect.outputs.append(allocator, copy.root(id));
            } else builder.stop();
            return builder.freeze(allocator);
        }

        // A query identifies an occurrence, never a particular column
        // or a node id in a temporary composition.
        const Request = struct { name: u32, rank: u32, callee: bool };

        fn request(self: Draw, base: ?u32) Request {
            const imported = base != null and self.name >= base.?;
            return .{
                .name = if (imported) self.name - base.? else self.name,
                .rank = if (self.tail) 0 else self.rank,
                .callee = imported,
            };
        }

        // Refine either operand at the seam. Keep the opposite graph
        // unchanged, including any selections already fixed there.
        const Refinements = struct {
            first: ?EffectSummary,
            frontier: Frontier = .{},
            callee: ?EffectSummary = null,
            pending: std.ArrayList(Cursor) = .empty,

            const Cursor = struct {
                source: EffectSummary,
                other: ?EffectSummary,
                draw: Draw,
                column: Id,
                callee: bool,
                frontier: Frontier,
                index: usize = 0,

                fn deinit(cursor: *Cursor, allocator: std.mem.Allocator) void {
                    cursor.source.deinit(allocator);
                    if (cursor.other) |*other| other.deinit(allocator);
                }
            };

            fn deinit(self: *Refinements, allocator: std.mem.Allocator) void {
                if (self.first) |*initial| initial.deinit(allocator);
                if (self.callee) |*callee| callee.deinit(allocator);
                for (self.pending.items) |*frame| frame.deinit(allocator);
                self.pending.deinit(allocator);
            }

            fn demand(self: *Refinements, allocator: std.mem.Allocator, incoming: *const EffectSummary, query: Request) !void {
                const source = if (query.callee) &(self.callee orelse return error.InvalidInterface) else incoming;
                for (source.nodes.items) |node| {
                    if (node != .draw or node.draw.name != query.name) continue;
                    var draw = node.draw;
                    draw.rank = query.rank;
                    try self.pending.ensureUnusedCapacity(allocator, 1);
                    self.pending.appendAssumeCapacity(.{
                        .source = source.share(),
                        .other = if (query.callee) incoming.share() else if (self.callee) |*callee| callee.share() else null,
                        .draw = draw,
                        .column = draw.column,
                        .callee = query.callee,
                        .frontier = self.frontier,
                    });
                    return;
                }
                return error.InvalidInterface;
            }

            fn next(self: *Refinements, allocator: std.mem.Allocator) !?EffectSummary {
                if (self.first) |state| {
                    self.first = null;
                    return state;
                }
                if (self.callee) |*callee| callee.deinit(allocator);
                self.callee = null;
                while (self.pending.items.len != 0) {
                    const cursor = &self.pending.items[self.pending.items.len - 1];
                    if (cursor.column == .no) {
                        cursor.deinit(allocator);
                        _ = self.pending.pop();
                        continue;
                    }
                    cursor.column = cursor.source.nodes.items[@intFromEnum(cursor.column)].column[1];
                    self.frontier = cursor.frontier;
                    const fixed = try cursor.draw.bind(allocator, &cursor.source, cursor.index);
                    cursor.index += 1;
                    if (cursor.callee) {
                        self.callee = fixed;
                        return cursor.other.?.share();
                    }
                    if (cursor.other) |*other| self.callee = other.share();
                    return fixed;
                }
                return null;
            }
        };

        // A scalar broadcasts. Columns must use the same permutation
        // and rank. Otherwise first bind one occurrence and remove it
        // from the other operands before asking the question again.
        const Rows = struct {
            nodes: []const Node,
            cursor: Id,
            values: [2]Id,
            columns: [2]?Id = .{ null, null },

            fn next(rows: *Rows) !?[2]Id {
                for (&rows.columns, &rows.values) |*column, *value| {
                    const id = column.* orelse continue;
                    if ((rows.cursor == .no) != (id == .no)) return error.InvalidInterface;
                    if (id == .no) continue;
                    const entry = rows.nodes[@intFromEnum(id)].column;
                    value.* = entry[0];
                    column.* = entry[1];
                }
                if (rows.cursor == .no) return null;
                rows.cursor = rows.nodes[@intFromEnum(rows.cursor)].column[1];
                return rows.values;
            }
        };

        fn zip(self: Draw, nodes: []const Node, values: [2]Id) ?Rows {
            var rows = Rows{ .nodes = nodes, .cursor = self.column, .values = values };
            for (values, &rows.columns) |value, *column| {
                const node = rows.nodes[@intFromEnum(value)];
                if (node != .draw) continue;
                if (node.draw.name != self.name or node.draw.rank != self.rank or node.draw.tail)
                    return null;
                column.* = node.draw.column;
            }
            return rows;
        }

        // Only discharge a query when all candidates establish it now.
        // Never learn equality or authority from any single candidate.
        fn checkRows(self: Draw, builder: *Builder, allocator: std.mem.Allocator, check: Check) !bool {
            if (check.use != .predicate and check.use != .destroy) return builder.distinguish(self);
            var pending = false;
            var rows = self.zip(builder.effect.nodes.items, .{ check.operand, check.other orelse .no }) orelse return builder.distinguish(self);
            while (try rows.next()) |pair| {
                if (check.use == .destroy) {
                    if (rows.nodes[@intFromEnum(pair[0])] != .fresh_custody) return builder.distinguish(self);
                } else if (check.other != null) {
                    if (builder.unresolved(pair[0]) or builder.unresolved(pair[1])) return builder.distinguish(self);
                    const a = @intFromEnum(pair[0]);
                    const b = @intFromEnum(pair[1]);
                    if (!check.expected and builder.inequalities.contains(.{ .left = @min(a, b), .right = @max(a, b) })) continue;
                    if (builder.compareIdentityLeaves(pair[0], pair[1])) |known| {
                        if (known != (if (check.expected) Id.yes else Id.no)) return builder.distinguish(self);
                    } else {
                        if (rows.nodes[a] != .input and rows.nodes[b] != .input) return builder.distinguish(self);
                        pending = true;
                    }
                } else if (!builder.proves(pair[0], check.expected)) {
                    if (rows.nodes[@intFromEnum(pair[0])] != .input or builder.proves(pair[0], !check.expected))
                        return builder.distinguish(self);
                    pending = true;
                }
            }
            if (pending) {
                // A diagnostic is an ordered root, not an assumption
                // about every candidate. A silent guard selects a path.
                if (check.origin == null) return builder.distinguish(self);
                try builder.appendCheck(allocator, check);
            }
            return true;
        }

        fn relation(self: Draw, builder: *Builder, values: [2]Id, kind: StorageRelation) !bool {
            var rows = self.zip(builder.effect.nodes.items, values) orelse return builder.distinguish(self);
            var known: ?bool = null;
            while (try rows.next()) |pair| {
                const a = builder.predicateTarget(pair[0], kind);
                const b = builder.predicateTarget(pair[1], kind);
                const lhs = rows.nodes[@intFromEnum(a)];
                const rhs = rows.nodes[@intFromEnum(b)];
                const holds = if (a == b) true else if (lhs == .storage_identity and rhs == .storage_identity)
                    builder.known_alias.relation(aliasRegion(builder.effect.ports, lhs.storage_identity), aliasRegion(builder.effect.ports, rhs.storage_identity), kind) orelse return builder.distinguish(self)
                else
                    return builder.distinguish(self);
                if (known != null and known.? != holds) return builder.distinguish(self);
                known = holds;
            }
            return known orelse error.InvalidInterface;
        }

        const Split = struct { selected: Id, rest: Id };

        fn split(builder: *Builder, allocator: std.mem.Allocator, prior: Id, width: usize) !Split {
            const nodes = builder.effect.nodes.items;
            const head = nodes[@intFromEnum(prior)];
            if (head == .member and head.member[1] == .no) return .{ .selected = head.member[0], .rest = .no };
            var rows: std.ArrayList(Id) = .empty;
            defer rows.deinit(allocator);
            var draw: Draw = undefined;
            if (head == .draw and head.draw.tail) {
                draw = head.draw;
                var column = draw.column;
                while (column != .no) {
                    const pair = nodes[@intFromEnum(column)].column;
                    try rows.append(allocator, pair[0]);
                    column = pair[1];
                }
            } else {
                var current = prior;
                while (current != .no) {
                    const node = nodes[@intFromEnum(current)];
                    if (node == .draw and node.draw.tail) return builder.distinguish(node.draw);
                    if (node != .member) return error.InvalidInterface;
                    try rows.append(allocator, node.member[0]);
                    current = node.member[1];
                }
                draw = .{ .name = try builder.freshName(), .rank = 0, .column = try list(builder, allocator, rows.items, .column), .tail = true };
            }
            if (draw.rank >= rows.items.len) return error.InvalidInterface;
            const fields = try allocator.alloc(struct { kind: Property.Kind, id: Id }, width);
            defer allocator.free(fields);
            const values = try allocator.alloc(Id, rows.items.len);
            defer allocator.free(values);
            for (fields) |*field| {
                for (rows.items, values, 0..) |*row, *value, i| {
                    const cell = builder.effect.nodes.items[@intFromEnum(row.*)];
                    if (cell != .product) return error.InvalidInterface;
                    if (i == 0) field.kind = cell.product.kind;
                    if (field.kind != cell.product.kind) return error.InvalidInterface;
                    value.* = cell.product.parts[0];
                    row.* = cell.product.parts[1];
                }
                field.id = try project(builder, allocator, draw.name, draw.rank, values);
            }
            if (!std.mem.allEqual(Id, rows.items, .no)) return error.InvalidInterface;
            var payload = Id.no;
            var i = fields.len;
            while (i > 0) {
                i -= 1;
                payload = try builder.intern(allocator, .{ .product = .{ .kind = fields[i].kind, .parts = .{ fields[i].id, payload } } });
            }
            draw.rank += 1;
            return .{ .selected = payload, .rest = if (draw.rank == rows.items.len) .no else try builder.intern(allocator, .{ .draw = draw }) };
        }
    };

    // A population is a linear tail with a finite prefix of actual bundles.
    // Order is a construction detail. A take ranges over every occurrence.
    // The unknown tail stays symbolic until checked exhaustion or binding.
    fn populationExtent(self: *const EffectSummary, root: Id) !struct { count: usize, entry: ?usize } {
        var tail = root;
        var count: usize = 0;
        while (tail != .no) {
            const node = self.nodes.items[@intFromEnum(tail)];
            if (node == .input and self.ports[node.input].kind == .remainder)
                return .{ .count = count, .entry = node.input };
            if (node == .draw and node.draw.tail) {
                var column = node.draw.column;
                while (column != .no) {
                    count += 1;
                    column = self.nodes.items[@intFromEnum(column)].column[1];
                }
                count -= node.draw.rank;
                break;
            }
            if (node != .member) return error.InvalidInterface;
            tail = node.member[1];
            count += 1;
        }
        return .{ .count = count, .entry = null };
    }

    // Two co-bound roles can produce empty(R) and {x,...} + R.
    // On the continuation only, fold the proven empty suffix. Keep
    // the original requirement on R, including on non-returning paths.
    fn afterExhaustion(allocator: std.mem.Allocator, builder: *Builder, root: Id) !Id {
        const graph = &builder.effect;
        const extent = try graph.populationExtent(root);
        const port = extent.entry orelse return root;
        if (!graph.requiresEmpty(port)) return root;
        const prefix = try allocator.alloc(Id, extent.count);
        defer allocator.free(prefix);
        var tail = root;
        for (prefix) |*member| {
            const row = graph.nodes.items[@intFromEnum(tail)].member;
            member.* = row[0];
            tail = row[1];
        }
        var result: Id = .no;
        var i = prefix.len;
        while (i != 0) {
            i -= 1;
            result = try builder.intern(allocator, .{ .member = .{ prefix[i], result } });
        }
        return result;
    }

    fn memberCount(self: *const EffectSummary) !usize {
        var count: usize = 0;
        for (self.ports, self.outputs.items) |port, output| {
            if (port.kind == .remainder) count += (try self.populationExtent(output)).count;
        }
        return count;
    }

    // Pack and unpack are the two directions of one ownership transfer.
    // Only the detached payload moves. Neither occupancy of the referent
    // nor its current generation or grant belongs to the stored value.
    fn transferBundle(builder: *Builder, allocator: std.mem.Allocator, bundle: elementary.Instruction.Bundle, selected: ?Id, diagnostic: DiagnosticId) !?Id {
        const ports = builder.effect.ports;
        _ = try bundle.end(ports.len);
        var cursor = selected orelse Id.no;
        var occupied = false;
        for (0..bundle.width) |offset| {
            const i: u32 = @intCast(bundle.start + if (selected != null) offset else bundle.width - offset - 1);
            if (ports[i].storageKind() != null and !Property.isFramePlace(ports[i].region)) return error.InvalidInterface;
            const kind = ports[i].kind;
            const empty: Id = switch (kind) {
                .value_occupied => blk: {
                    if (occupied) return error.InvalidInterface;
                    occupied = true;
                    if (!try builder.recordCheck(allocator, .{
                        .operand = try builder.read(allocator, i, ports),
                        .expected = selected == null,
                        .origin = diagnostic,
                    })) return null;
                    break :blk .no;
                },
                .value_custody => blk: {
                    if (!try builder.checkAvailable(allocator, i, selected == null, diagnostic)) return null;
                    break :blk try builder.intern(allocator, .vacant_custody);
                },
                .reference_origin, .generation_snapshot => try builder.intern(allocator, .absent_observation),
                .backing_valid, .local_control => .no,
                else => return error.InvalidInterface,
            };
            if (selected != null) {
                const node = builder.effect.nodes.items[@intFromEnum(cursor)];
                if (node != .product or node.product.kind != kind) return error.InvalidInterface;
                try builder.write(allocator, i, kind, node.product.parts[0]);
                cursor = node.product.parts[1];
            } else {
                cursor = try builder.intern(allocator, .{ .product = .{ .kind = kind, .parts = .{ try builder.read(allocator, i, ports), cursor } } });
                try builder.write(allocator, i, kind, empty);
            }
        }
        if (!occupied or (selected != null and cursor != .no)) return error.InvalidInterface;
        return cursor;
    }

    fn populationStep(builder: *Builder, allocator: std.mem.Allocator, step: elementary.Instruction.Population, origin: ?DiagnosticId) !bool {
        const ports = builder.effect.ports;
        if (step.root >= ports.len or ports[step.root].kind != .remainder) return error.InvalidInterface;
        const prior = try builder.read(allocator, step.root, ports);
        const next: Id = switch (step.action) {
            .begin => blk: {
                const entry = builder.effect.nodes.items[@intFromEnum(prior)];
                if (entry != .input or entry.input != step.root) return error.InvalidInterface;
                break :blk .no;
            },
            .require_empty => blk: {
                if (!try builder.recordCheck(allocator, .{
                    .operand = prior,
                    .use = .exhausted,
                    .expected = false,
                    .origin = origin orelse return error.InvalidInterface,
                })) return false;
                break :blk .no;
            },
            .insert => |source| blk: {
                const payload = (try transferBundle(builder, allocator, source, null, origin orelse return error.InvalidInterface)) orelse return false;
                break :blk try builder.intern(allocator, .{ .member = .{ payload, prior } });
            },
            .take => |take| blk: {
                const diagnostic = origin orelse return error.InvalidInterface;
                if (prior == .no) return builder.recordCheck(allocator, .{ .operand = .no, .expected = true, .origin = diagnostic });
                const split = try Draw.split(builder, allocator, prior, take.width);
                _ = (try transferBundle(builder, allocator, take, split.selected, diagnostic)) orelse return false;
                break :blk split.rest;
            },
        };
        try builder.write(allocator, step.root, .remainder, next);
        return true;
    }

    // All operations see the current definitions, including writes earlier
    // in the same expression. Only the enclosing publisher closes the DAG.
    fn applyStream(builder: *Builder, allocator: std.mem.Allocator, coordinates: *const Coordinates, instructions: anytype) anyerror!bool {
        const ports = builder.effect.ports;
        var copies: ParallelCopy = .{};
        defer copies.pending.deinit(allocator);
        while (try instructions.next(allocator)) |instruction| {
            if (!instruction.parallel_copy) {
                try copies.commit(allocator, builder);
            } else switch (instruction.operation) {
                .observe => {},
                .property => |op| switch (op.action) {
                    .clear_observation => {},
                    .copy => if (op.target.kind != .variant_tag) return error.InvalidProperty,
                    // Private activation bits and discriminants commit
                    // alongside the observations of a structural value.
                    .set => switch (op.target.kind) {
                        .variant_tag, .local_control, .value_occupied => {},
                        else => return error.InvalidProperty,
                    },
                    else => return error.InvalidProperty,
                },
                else => return error.InvalidProperty,
            }
            const operation = switch (instruction.operation) {
                .population => |step| {
                    if (!try populationStep(builder, allocator, step, instruction.diagnostic)) return false;
                    continue;
                },
                .property => |operation| operation,
                .require_entry => |permission| {
                    if (permission.kind != .authority and
                        permission.kind != .read_authority) return error.InvalidProperty;
                    if (!try builder.recordCheck(allocator, .{
                        .operand = try builder.intern(allocator, .{ .ambient = permission }),
                        .origin = instruction.diagnostic orelse return error.InvalidProperty,
                        .expected = true,
                    })) return false;
                    continue;
                },
                .open_lexical_storage => |storage| {
                    if (!Property.isLexicalRegion(storage.region)) return error.InvalidProperty;
                    try builder.openStorage(allocator, coordinates, storage.region, storage.writable);
                    continue;
                },
                .establish_storage => |storage| {
                    if (storage.receipt.kind != .acquisition_receipt) return error.InvalidProperty;
                    const receipt = coordinates.get(storage.receipt) orelse return error.InvalidInterface;
                    const region = storage.region;
                    const custody = coordinates.get(.{ .region = region, .kind = .custody }) orelse return error.InvalidInterface;
                    const origin = coordinates.get(.{ .region = region, .kind = .acquisition_origin }) orelse return error.InvalidInterface;
                    const backing = coordinates.get(.{ .region = region, .kind = .backing_valid }) orelse return error.InvalidInterface;
                    const occupancy = coordinates.get(.{ .region = region, .kind = .occupancy }) orelse return error.InvalidInterface;
                    if (!try builder.checkAvailable(allocator, receipt, true, instruction.diagnostic))
                        return false;
                    if (!try builder.requireVacantStorage(
                        allocator,
                        try builder.read(allocator, backing, ports),
                        try builder.read(allocator, occupancy, ports),
                        try builder.read(allocator, custody, ports),
                        storage.vacant,
                    )) return false;

                    // Retain the identity in a non-consumable property
                    // before clearing the slot that granted authorization.
                    try builder.write(allocator, origin, .acquisition_origin, try builder.read(allocator, receipt, ports));
                    try builder.write(allocator, receipt, .acquisition_receipt, try builder.intern(allocator, .absent_receipt));
                    try builder.write(allocator, custody, .custody, try builder.freshIdentity(allocator, .fresh_custody));
                    try builder.openStorage(allocator, coordinates, region, true);
                    try builder.write(allocator, occupancy, .occupancy, .no);
                    continue;
                },
                .observe => |transfer| {
                    const source = transfer.source;
                    const destination = transfer.destination;
                    const moving = transfer.mode == .move;
                    if (moving and (!std.meta.eql(source, elementary.ObservationSource.stored(source.region)) or
                        source.region == destination or instruction.parallel_copy)) return error.InvalidProperty;
                    const bound: ?elementary.ObservationSource = switch (transfer.mode) {
                        .restrict, .select_slot => |anchor| anchor,
                        .borrow => |loan| loan.bound,
                        else => null,
                    };
                    if (bound != null and instruction.parallel_copy) return error.InvalidProperty;
                    // A region owns its own backing validity. Only a detached
                    // observation carries the target's backing bit with it.
                    const detached = !coordinates.contains(.{ .region = destination, .kind = .generation }) and
                        coordinates.contains(.{ .region = destination, .kind = .backing_valid });
                    const capture = source.observation.kind == .generation;
                    const live = if (capture or detached) try Observation.component(builder, allocator, coordinates, source, .backing_valid) else Id.no;
                    if (capture and !try builder.recordCheck(allocator, .{
                        .operand = live,
                        .expected = true,
                        .origin = instruction.diagnostic,
                    })) return false;

                    // Read both complete terms before committing any component.
                    // Neither operand needs a separate slot to name its origin.
                    var saved = try Observation.load(builder, allocator, coordinates, source);
                    if (bound) |anchor| {
                        if (!try builder.recordCheck(allocator, .{
                            .operand = try Observation.component(builder, allocator, coordinates, anchor, .backing_valid),
                            .expected = true,
                            .origin = instruction.diagnostic,
                        })) return false;
                        const other = try Observation.load(builder, allocator, coordinates, anchor);
                        const name = if (transfer.mode == .select_slot) try builder.freshName() else null;
                        for ([_]*Id{ &saved.origin, &saved.snapshot }, [_]Id{ other.origin, other.snapshot }) |target, dependency| {
                            const pair = [2]Id{ target.*, dependency };
                            target.* = try builder.intern(allocator, switch (transfer.mode) {
                                .restrict => .{ .restricted = pair },
                                .borrow => |loan| .{ .borrowed = .{ .parts = pair, .writable = loan.writable } },
                                .select_slot => .{ .dependent = .{ .name = name.?, .parts = pair } },
                                else => unreachable,
                            });
                        }
                    } else if (transfer.mode == .share) {
                        if (!capture or source.projection != null) return error.InvalidProperty;
                        saved.origin = try builder.intern(allocator, .{ .storage_identity = coordinates.get(.{ .region = source.region, .kind = .shared }) orelse return error.InvalidInterface });
                    } else if (transfer.mode == .lifetime) {
                        saved.origin = try builder.intern(allocator, .{ .lifetime_root = saved.origin });
                    }
                    for ([_]Property.Kind{ .reference_origin, .generation_snapshot, .backing_valid }, [_]Id{ saved.origin, saved.snapshot, if (capture) .yes else live }) |kind, value| {
                        if (kind == .backing_valid and !detached) continue;
                        const target = coordinates.get(.{ .region = destination, .kind = kind }) orelse return error.InvalidInterface;
                        try copies.write(allocator, builder, instruction.parallel_copy, target, kind, value);
                    }
                    if (moving) {
                        const absent = try builder.intern(allocator, .absent_observation);
                        for ([_]Property.Kind{ .reference_origin, .generation_snapshot }) |kind| {
                            const port = coordinates.get(.{ .region = source.region, .kind = kind }) orelse return error.InvalidInterface;
                            try builder.write(allocator, port, kind, absent);
                        }
                    }
                    continue;
                },
                .loan => |loan| {
                    const receipt = coordinates.get(loan.receipt) orelse return error.InvalidInterface;
                    const site = instruction.diagnostic orelse return error.InvalidProperty;
                    if (!try builder.checkAvailable(allocator, receipt, true, site))
                        return false;
                    const token = try builder.read(allocator, receipt, ports);
                    const targets = loan.grants();
                    // The submitter reclaims its source on copy. Captures
                    // survive until completion. Only shared reads with the
                    // same lifetime can use a common grant.
                    if (loan.phase == .lend) for (targets, 0..) |target, i| {
                        if (target.sharedCapture()) continue;
                        for (targets, 0..) |other, j| {
                            if (i == j or (j < i and !other.sharedCapture())) continue;
                            if (!try builder.requireSeparate(allocator, coordinates, .{
                                .{ .region = target.region, .kind = .authority },
                                .{ .region = other.region, .kind = .authority },
                            }, .overlap, loan.separation orelse site)) return false;
                        }
                    };
                    // One handoff. Every grant reads the same pre-state,
                    // including when two reads name the same storage.
                    for (targets) |target| for ([_]Property.Kind{ .read_authority, .authority }) |kind| {
                        const port = coordinates.get(.{ .region = target.region, .kind = kind }) orelse return error.InvalidInterface;
                        const prior = try builder.read(allocator, port, ports);
                        const shared = target.mode == .read and kind == .read_authority;
                        const claim = loan.phase != .lend and !shared;
                        // A reader only borrows read access. Writes remain
                        // suspended until the last matching reader returns,
                        // even if the original grant was already absent.
                        const restrict_only = loan.phase == .lend and target.sharedCapture() and kind == .authority;
                        if (!restrict_only and !try builder.recordCheck(allocator, .{
                            .operand = prior,
                            .other = if (claim) token else null,
                            .expected = true,
                            .origin = site,
                            .use = if (loan.phase == .lend and kind == .read_authority)
                                .lend
                            else if (!claim) .predicate else if (target.until == .copied) .holds_copy else .holds_execution,
                        })) return false;
                        if (shared) continue;
                        switch (loan.phase) {
                            .lend => try copies.write(allocator, builder, true, port, kind, try builder.intern(allocator, .{
                                .suspended = .{ .parts = .{ prior, token }, .until = target.until },
                            })),
                            .enter_worker => try copies.write(allocator, builder, true, port, kind, if (target.mode == .exclusive) .yes else .no),
                            .require => {},
                        }
                    };
                    try copies.commit(allocator, builder);
                    continue;
                },
                .end_storage_lifetime, .retire_storage => {
                    const retire = instruction.operation == .retire_storage;
                    const region = if (retire) instruction.operation.retire_storage else instruction.operation.end_storage_lifetime.region;
                    const scope = !retire and instruction.operation.end_storage_lifetime.cause == .scope;
                    // A later synchronization cannot make an earlier
                    // end of storage safe, even on a path that diverges.
                    if (scope or retire) {
                        const write = coordinates.get(.{ .region = region, .kind = .authority }) orelse return error.InvalidInterface;
                        if (!try builder.recordCheck(allocator, .{
                            .operand = try builder.read(allocator, write, ports),
                            .use = .unloaned,
                            .expected = true,
                            .origin = instruction.diagnostic,
                        })) return false;
                    }
                    if (scope) {
                        if (!Property.isLexicalRegion(region)) return error.InvalidProperty;
                    } else {
                        const required: Property.Kind = if (retire) .custody else .authority;
                        const permission = coordinates.get(.{ .region = region, .kind = required }) orelse return error.InvalidInterface;
                        const vacant = if (retire) try builder.intern(allocator, .vacant_custody) else null;
                        if (!try builder.recordCheck(allocator, .{
                            .operand = try builder.read(allocator, permission, ports),
                            .other = vacant,
                            .expected = !retire,
                            .origin = instruction.diagnostic,
                        })) return false;
                        if (vacant) |value| {
                            const occupancy = coordinates.get(.{ .region = region, .kind = .occupancy }) orelse return error.InvalidInterface;
                            if (!try builder.recordCheck(allocator, .{
                                .operand = try builder.read(allocator, occupancy, ports),
                                .expected = false,
                                .origin = instruction.diagnostic,
                            })) return false;
                            try builder.write(allocator, permission, .custody, value);
                        }
                    }

                    // Closing access neither overwrites contents nor consumes
                    // custody. Reopening a lexical slot creates a new generation.
                    for ([_]Property.Kind{ .backing_valid, .authority, .read_authority }) |kind| {
                        const port = coordinates.get(.{ .region = region, .kind = kind }) orelse return error.InvalidInterface;
                        try builder.write(allocator, port, kind, .no);
                    }
                    if (!scope) {
                        const generation = coordinates.get(.{ .region = region, .kind = .generation }) orelse return error.InvalidInterface;
                        try builder.write(allocator, generation, .generation, try builder.fresh(allocator));
                    }
                    continue;
                },
                .access_observation => |access| {
                    if (!try applyObservation(builder, allocator, coordinates, access)) return false;
                    continue;
                },
                .stop => {
                    _ = try builder.recordCheck(allocator, .{
                        .operand = .no,
                        .expected = true,
                        .origin = instruction.diagnostic,
                    });
                    return false;
                },
                .reflect_projection => |projection| {
                    const left = coordinates.get(projection.containers[0]) orelse return error.InvalidInterface;
                    const right = coordinates.get(projection.containers[1]) orelse return error.InvalidInterface;
                    const source = coordinates.get(projection.source) orelse return error.InvalidInterface;
                    const target = coordinates.get(projection.target) orelse return error.InvalidInterface;
                    const kind = projection.source.kind;
                    if (kind != projection.target.kind or (kind != .reference_origin and kind != .generation_snapshot) or
                        !ports[left].kind.followsStorageAlias() or !ports[right].kind.followsStorageAlias()) return error.InvalidProperty;
                    const value = try builder.intern(allocator, .{ .select = .{
                        .read = left,
                        .write = right,
                        .value = try builder.read(allocator, source, ports),
                        .fallback = try builder.read(allocator, target, ports),
                    } });
                    try builder.write(allocator, target, kind, value);
                    continue;
                },
                .require_separation => |separation| {
                    if (!try builder.requireSeparate(allocator, coordinates, separation.operands, separation.relation, instruction.diagnostic)) return false;
                    continue;
                },
            };
            const property = operation.target;
            const port = coordinates.get(property) orelse return error.InvalidInterface;
            try operation.validate();
            switch (operation.action) {
                .set, .copy, .fresh, .acquire_custody, .clear_custody, .clear_observation, .clear_receipt, .name_lexical_storage => {
                    const value: Id = switch (operation.action) {
                        .set => |value| if (value) .yes else .no,
                        .fresh => fresh: {
                            if (!property.kind.isReceipt()) break :fresh try builder.fresh(allocator);
                            if (!try builder.checkAvailable(allocator, port, false, instruction.diagnostic))
                                return false;
                            break :fresh try builder.intern(allocator, .{ .fresh_receipt = .{ .name = try builder.freshName() } });
                        },
                        .acquire_custody => acquire: {
                            const diagnostic = instruction.diagnostic orelse return error.InvalidProperty;
                            if (!try builder.checkAvailable(allocator, port, false, diagnostic))
                                return false;
                            break :acquire try builder.freshIdentity(allocator, .fresh_custody);
                        },
                        .clear_custody => try builder.intern(allocator, .vacant_custody),
                        .name_lexical_storage => try builder.intern(allocator, .{ .storage_identity = port }),
                        .clear_receipt => try builder.intern(allocator, .absent_receipt),
                        .clear_observation => switch (property.kind) {
                            .reference_origin, .generation_snapshot => try builder.intern(allocator, .absent_observation),
                            // Identity tests compare tokens. A live access
                            // also needs backing validity, which clearing
                            // an inactive observation always removes.
                            .backing_valid => .no,
                            else => unreachable,
                        },
                        .copy => capture: {
                            const source = coordinates.get(operation.operand()) orelse
                                return error.InvalidInterface;
                            // Read and write name the same storage under every substitution.
                            if (source == port) continue;
                            break :capture try builder.read(allocator, source, ports);
                        },
                        else => unreachable,
                    };
                    try copies.write(allocator, builder, instruction.parallel_copy, port, property.kind, value);
                },
                .require, .authorize => {
                    if (!std.meta.eql(property, operation.operand())) return error.UnsupportedProjection;
                    const operand = try builder.read(allocator, port, ports);
                    if (!try builder.recordCheck(allocator, .{
                        .operand = operand,
                        .expected = if (operation.action == .authorize) true else operation.action.require,
                        .origin = instruction.diagnostic,
                        .use = if (operation.action == .authorize) .authorization else .predicate,
                    })) return false;
                },
                .issue_receipt_if => {
                    const success = coordinates.get(operation.operand()) orelse return error.InvalidInterface;
                    if (!try builder.checkAvailable(allocator, port, false, instruction.diagnostic))
                        return false;
                    const value = try builder.intern(allocator, .{ .select = .{
                        .control = true,
                        .read = success,
                        .write = success,
                        .value = try builder.intern(allocator, .{ .fresh_receipt = .{ .name = try builder.freshName() } }),
                        .fallback = try builder.intern(allocator, .absent_receipt),
                    } });
                    try builder.write(allocator, port, property.kind, value);
                },
                .move_linear => {
                    const source = coordinates.get(operation.operand()) orelse return error.InvalidInterface;
                    if (source == port) continue;
                    const value = try builder.read(allocator, source, ports);
                    const absent = try builder.intern(allocator, if (property.kind.isCustody()) .vacant_custody else .absent_receipt);
                    if (!try builder.checkAvailable(allocator, port, false, instruction.diagnostic))
                        return false;
                    try builder.write(allocator, source, operation.operand().kind, absent);
                    try builder.write(allocator, port, property.kind, value);
                },
                .destroy_custody => {
                    const vacant = try builder.intern(allocator, .vacant_custody);
                    if (!try builder.recordCheck(allocator, .{
                        .operand = try builder.read(allocator, port, ports),
                        .expected = false,
                        .other = vacant,
                        .origin = instruction.diagnostic,
                        .use = .destroy,
                    })) return false;
                    try builder.write(allocator, port, property.kind, vacant);
                },
                .release_loan => |event| {
                    _ = try builder.recordCheck(allocator, .{
                        .operand = try builder.read(allocator, port, ports),
                        .expected = true,
                        .origin = null,
                        .use = switch (event) {
                            .copied => .copied,
                            .completed => .completed,
                        },
                    });
                },
                .require_available, .consume_receipt => {
                    const available = switch (operation.action) {
                        .require_available => |expected| expected,
                        .consume_receipt => true,
                        else => unreachable,
                    };
                    if (!try builder.checkAvailable(allocator, port, available, instruction.diagnostic))
                        return false;
                    if (operation.action == .consume_receipt)
                        try builder.write(allocator, port, property.kind, try builder.intern(allocator, .absent_receipt));
                },
                .require_identity, .require_location => {
                    const location = operation.action == .require_location;
                    const expected = location or operation.action.require_identity;
                    if (!std.meta.eql(property, operation.operand())) return error.UnsupportedProjection;
                    const other = coordinates.get(operation.other.?) orelse return error.InvalidInterface;
                    if (!try builder.recordCheck(allocator, .{
                        .operand = try builder.read(allocator, port, ports),
                        .expected = expected,
                        .origin = instruction.diagnostic,
                        .other = if (location) try builder.intern(allocator, .{ .storage_identity = other }) else try builder.read(allocator, other, ports),
                    })) return false;
                },
            }
        }
        try copies.commit(allocator, builder);
        return true;
    }

    fn acquireOnInterface(self: *const EffectSummary, allocator: std.mem.Allocator, outcome: Property, receipt: Property, diagnostic: DiagnosticId) ![2]EffectSummary {
        var effects: [2]EffectSummary = undefined;
        var count: usize = 0;
        errdefer for (effects[0..count]) |*effect| effect.deinit(allocator);
        for ([_]bool{ false, true }) |success| {
            const operations = try elementary.Instruction.acquisition(outcome, receipt, diagnostic, success);
            var stream: elementary.Instruction.Cursor = .{ .remaining = &operations };
            effects[count] = try self.publishOnInterface(allocator, &stream);
            count += 1;
        }
        return effects;
    }

    pub fn literalControlBinding(value: bool) u32 {
        return std.math.maxInt(u32) - @as(u32, @intFromBool(value));
    }

    fn boundControl(port: u32) ?Id {
        if (port == literalControlBinding(false)) return .no;
        if (port == literalControlBinding(true)) return .yes;
        return null;
    }

    fn disabledEffect(allocator: std.mem.Allocator, ports: []const Property) !EffectSummary {
        var effect: EffectSummary = .{ .ports = try allocator.dupe(Property, ports), .has_normal_exit = false };
        errdefer effect.deinit(allocator);
        try effect.nodes.appendSlice(allocator, &.{ .{ .constant = false }, .{ .constant = true } });
        return effect.seal(allocator);
    }

    fn alwaysDisabled(self: *const EffectSummary) bool {
        return !self.has_normal_exit and (self.checks.items.len == 0 or (self.checks.items.len == 1 and
            self.checks.items[0].origin == null and self.checks.items[0].other == null and
            self.checks.items[0].operand == (if (self.checks.items[0].expected) Id.no else Id.yes)));
    }

    fn provesChecks(self: *const EffectSummary, suffix: *const EffectSummary) bool {
        if (!suffix.checks_only or !suffix.has_normal_exit) return false;
        for (suffix.checks.items) |check| {
            if (check.other != null) return false;
            const operand = suffix.nodes.items[@intFromEnum(check.operand)];
            if (operand != .input) return false;
            if (self.outputs.items[operand.input] != (if (check.expected) Id.yes else Id.no)) return false;
        }
        return true;
    }

    // Bind a publication in a caller interface without replaying its
    // body. Unbound caller slots may still observe a write via aliasing.
    pub fn rebind(self: *const EffectSummary, allocator: std.mem.Allocator, ports: []const Property, binding: []const u32) !EffectSummary {
        return self.composeBound(allocator, ports, binding, null, null);
    }

    pub fn thenBound(first: *const EffectSummary, allocator: std.mem.Allocator, second: *const EffectSummary, binding: []const u32) !EffectSummary {
        return second.composeBound(allocator, first.ports, binding, first, null);
    }

    pub fn composeBound(self: *const EffectSummary, allocator: std.mem.Allocator, ports: []const Property, binding: []const u32, prefix: ?*const EffectSummary, diagnostics: ?DiagnosticBinding) !EffectSummary {
        return self.composeBoundPorts(allocator, ports, binding, prefix, diagnostics, .{ .input_count = self.ports.len, .diagnostic = null });
    }

    // A structural omission has no possible alias. An inactive payload
    // or an unavailable grant alone carries no such separation proof.
    const absent_role = std.math.maxInt(u32) - 5;
    pub const absent_input = std.math.maxInt(u32) - 4;
    const symbolic_storage = std.math.maxInt(u32) - 3;
    pub const discarded_result = std.math.maxInt(u32) - 2;

    fn absentBinding(port: u32) bool {
        return port == absent_input or port == absent_role;
    }

    pub fn composeCall(self: *const EffectSummary, allocator: std.mem.Allocator, ports: []const Property, binding: []const u32, prefix: ?*const EffectSummary, diagnostics: ?DiagnosticBinding, input_count: usize, result_vacancy: ?DiagnosticId) !EffectSummary {
        return self.composeBoundPorts(allocator, ports, binding, prefix, diagnostics, .{ .input_count = input_count, .diagnostic = result_vacancy });
    }

    fn composeBoundPorts(self: *const EffectSummary, allocator: std.mem.Allocator, ports: []const Property, binding: []const u32, prefix: ?*const EffectSummary, diagnostics: ?DiagnosticBinding, call: CallBinding) !EffectSummary {
        var plan = try self.planBinding(allocator, ports, binding, prefix, call);
        defer plan.deinit(allocator);
        if (plan.positional) {
            if (prefix) |prior| return prior.thenCompatible(allocator, self, diagnostics);
            if (diagnostics) |remap| return self.bindDiagnostics(allocator, remap);
            return self.share();
        }
        if (prefix) |prior| {
            if (prior.owner != null and (!prior.has_normal_exit or plan.unchanged)) return prior.share();
        }
        return self.composeTerms(allocator, ports, binding, prefix, diagnostics, null, plan.live, call);
    }

    const BindingPlan = struct {
        positional: bool = false,
        unchanged: bool = false,
        live: ?std.DynamicBitSetUnmanaged = null,
        shared: std.ArrayList(SharedPopulation) = .empty,

        fn deinit(self: *BindingPlan, allocator: std.mem.Allocator) void {
            if (self.live) |*roots| roots.deinit(allocator);
            self.shared.deinit(allocator);
        }
    };

    fn planBinding(self: *const EffectSummary, allocator: std.mem.Allocator, ports: []const Property, binding: []const u32, prefix: ?*const EffectSummary, call: CallBinding) !BindingPlan {
        const input_count = call.input_count;
        const origins = call.origins;
        if (prefix) |effect| {
            if (!sameInterface(effect.ports, ports)) return error.InvalidInterface;
        }
        if (binding.len != self.ports.len or input_count > binding.len) return error.InvalidInterface;
        const has_linear_results = for (self.ports[input_count..]) |property| {
            if (property.kind.requiresVacantResult()) break true;
        } else false;
        if (call.worker != null and !has_linear_results) return error.InvalidInterface;
        if (call.openings.len == 0 and origins.len == 0 and !has_linear_results and self.owner != null and self.ports.len == ports.len) positional: {
            for (binding, self.ports, ports, 0..) |index, formal, actual, position|
                if (index != position or !std.meta.eql(formal, actual)) break :positional;
            return .{ .positional = true };
        }
        // A published prefix already certifies an identical interface.
        // Only a new interface needs a uniqueness index.
        if (prefix == null or prefix.?.interface_owner == null) {
            var coordinates: std.AutoHashMapUnmanaged(Property, void) = .empty;
            defer coordinates.deinit(allocator);
            for (ports) |port| {
                const entry = try coordinates.getOrPut(allocator, port);
                if (entry.found_existing) return error.InvalidInterface;
            }
        }
        var regions: std.AutoHashMapUnmanaged(u32, u32) = .empty;
        defer regions.deinit(allocator);
        var backing_slots: std.AutoHashMapUnmanaged(u32, void) = .empty;
        defer backing_slots.deinit(allocator);
        var plan: BindingPlan = .{};
        errdefer plan.deinit(allocator);
        var independent_slots: std.AutoHashMapUnmanaged(u64, usize) = .empty;
        defer independent_slots.deinit(allocator);
        for (self.ports, binding, 0..) |formal, index, ordinal| {
            if (ordinal < origins.len and origins[ordinal] != null) {
                if (ordinal >= input_count or prefix == null) return error.InvalidInterface;
                if (origins[ordinal].?.snapshot) |snapshot| {
                    if (formal.kind != .generation or snapshot >= input_count or
                        self.ports[snapshot].kind != .generation_snapshot or self.ports[snapshot].region != formal.region) return error.InvalidInterface;
                    if (self.has_normal_exit and !self.exitPreservesEntry(snapshot) and
                        !self.exitObservesGeneration(ordinal, snapshot)) return error.UnsupportedBody;
                }
                if (index == symbolic_storage) continue;
                // The selected field has physical version and custody
                // ports, but its view still includes the parent. Read via
                // the view and install the effects at those physical ports.
                if (index < ports.len and Target.fieldComponent(formal.kind) == ports[index].kind) {
                    if (self.has_normal_exit and !self.exitPreservesEntry(ordinal) and !self.reflectsWrites(ordinal) and
                        !self.vacatesOwner(formal.region)) return error.UnsupportedProjection;
                    continue;
                }
            }
            if (absentBinding(index)) {
                if (ordinal >= input_count) return error.UnsupportedBody;
                // A missing frame can receive the reflection of another
                // write. It must never swallow a write of its own.
                if (index == absent_role and self.has_normal_exit and !self.exitPreservesEntry(ordinal) and
                    !self.reflectsWrites(ordinal)) return error.UnsupportedProjection;
                switch (formal.kind) {
                    .generation, .generation_snapshot, .reference_origin, .occupancy, .backing_valid, .authority, .read_authority => {},
                    // A dormant referent can frame a token but cannot
                    // manufacture one. Import still rejects an actual read.
                    .custody => if (self.has_normal_exit and !self.exitForwardsEntry(ordinal)) return error.UnsupportedBody,
                    else => return error.UnsupportedBody,
                }
                continue;
            }
            if (index == discarded_result) {
                if (ordinal < input_count or formal.kind.followsStorageAlias() or formal.kind.requiresDisposition())
                    return error.ObservableInput;
                continue;
            }
            if (boundControl(index) != null) {
                if (!formal.kind.isControl()) return error.InvalidInterface;
                continue;
            }
            if (index >= ports.len) return error.InvalidInterface;
            if (Property.isLexicalRegion(formal.region) and !std.meta.eql(formal, ports[index])) {
                // A returned backing is fresh in the caller's private frame.
                // Ordinary lexical identities must never escape or be renamed.
                if (ordinal < input_count or !Property.isLexicalRegion(ports[index].region)) return error.InvalidInterface;
                for (self.ports[input_count..]) |output| {
                    if (output.region == formal.region and output.kind == .acquisition_origin) break;
                } else return error.InvalidInterface;
            }
            const actual = ports[index].kind;
            const binds_initialization = formal.kind == .local_control and actual == .occupancy and
                Property.isLexicalRegion(ports[index].region);
            const binds_value = Property.isLexicalRegion(ports[index].region) and formal.kind == actual.valueKind();
            // An address expression borrows the entry generation directly.
            // Its temporary observation has no caller slot to write back.
            const captures = ordinal < input_count and formal.kind == .generation_snapshot and actual == .generation;
            if (formal.kind != actual and !captures and !binds_value and !(formal.kind == .control and actual == .local_control) and !binds_initialization)
                return error.InvalidInterface;
            // Value slots do not reflect writes through aliases. Coalescing
            // two reads is safe, but taking the last output of a changed
            // pair would lose a renewal or consume one owner twice.
            switch (formal.kind) {
                .remainder, .acquisition_receipt, .execution_receipt, .value_custody, .value_generation => {
                    // Return destinations are written after argument consumption.
                    // A moved input can be its own result destination.
                    const result = ordinal >= input_count and (formal.kind == .value_custody or formal.kind == .value_generation);
                    const key = @as(u64, index) | (@as(u64, @intFromBool(result)) << 32);
                    const slot = try independent_slots.getOrPut(allocator, key);
                    if (!slot.found_existing) {
                        slot.value_ptr.* = ordinal;
                    } else switch (formal.kind) {
                        .acquisition_receipt, .execution_receipt => return error.ConflictingReceiptBindings,
                        .remainder => if (call.domain_frame) {
                            try self.mergePopulation(allocator, &plan, binding, slot.value_ptr.*, ordinal);
                        } else if (!self.exitForwardsEntry(ordinal) or !self.exitForwardsEntry(slot.value_ptr.*)) return error.UnsupportedOpaquePayload,
                        else => if (!self.exitForwardsEntry(ordinal) or !self.exitForwardsEntry(slot.value_ptr.*)) return error.UnsupportedProjection,
                    }
                },
                else => {},
            }
            if (has_linear_results) {
                const backing_result = ordinal >= input_count and formal.kind == .acquisition_origin;
                const storage_input = ordinal < input_count and switch (formal.kind) {
                    .occupancy, .generation, .authority, .read_authority, .custody, .acquisition_origin => true,
                    else => false,
                };
                if (backing_result or storage_input) {
                    const slot = try backing_slots.getOrPut(allocator, ports[index].region);
                    if (backing_result and slot.found_existing) return error.ConflictingBackingBindings;
                }
            }
            // An observation slot binds independently of the storage its
            // entry value selects. Its origin and snapshot are value outputs.
            if (formal.kind.isControl() or formal.kind == .generation_snapshot or formal.kind == .reference_origin or formal.kind.isReceipt()) continue;
            const entry = try regions.getOrPut(allocator, formal.region);
            if (entry.found_existing and entry.value_ptr.* != ports[index].region) return error.InvalidInterface;
            entry.value_ptr.* = ports[index].region;
        }

        var live: ?std.DynamicBitSetUnmanaged = null;
        // An unchanged selected exit is supplied by the caller's frame.
        // Importing it as a read would demand a concrete referent even for
        // pure forwarding. Checks and changed exits still root their inputs.
        const partial = for (binding) |port| {
            if (port == discarded_result or absentBinding(port)) break true;
        } else false;
        if (origins.len != 0 or partial or call.population_names != null) {
            // A complete binding supplies entry storage even for result
            // slots (e.g. acquisition vacancy checks). Preserve the stricter
            // local projection check when discarding coordinates.
            live = try self.checkLocalProjection(allocator, if (partial) input_count else self.ports.len, binding, .{ .origins = origins, .supplied = call.population_names != null });
        }

        plan.unchanged = self.identity and !has_linear_results;
        plan.live = live;
        return plan;
    }

    // A non-injective call binding creates one join per actual
    // population. All checks still run, including terminal ones. Only
    // the retained post-state needs a producer on a normal continuation.
    const SharedPopulation = struct {
        root: u32,
        producer: usize,
        witness: [2]?Id = .{ null, null },

        // bind-if-vacant is directional. After it succeeds a later
        // access through an alias sees the installed observation. Use
        // the mapped slot, never equality of two possibly vacant terms.
        fn observe(self: *SharedPopulation, actual: u32, bound: *Check) void {
            const start = self.root - PopulationHeader.witnesses;
            if (actual < start or actual >= start + self.witness.len) return;
            const installed = &self.witness[actual - start];
            if (installed.*) |prior| bound.operand = prior;
            if (bound.use == .match_if_present) installed.* = bound.other;
        }

        fn frames(self: SharedPopulation, port: u32, formal: usize) bool {
            const start = self.root - PopulationHeader.endpoints;
            if (port < start or port > self.root + 1) return false;
            return formal != self.producer - PopulationHeader.endpoints + (port - start);
        }
    };

    const Retention = enum { framed, closed, retained };

    fn retention(self: *const EffectSummary, root: usize) !Retention {
        if (root < PopulationHeader.endpoints or root + 1 >= self.ports.len or
            self.ports[root + 1].kind != .local_control or self.ports[root + 1].region != self.ports[root].region)
            return error.InvalidInterface;
        if (self.exitForwardsEntry(root) and self.exitForwardsEntry(root + 1)) return .framed;
        if (self.exitIsBooleanConstant(root + 1, true)) return .retained;
        if (self.outputs.items[root] == .no and self.requiresEmpty(root) and self.exitIsBooleanConstant(root + 1, false))
            return .closed;
        return error.UnsupportedOpaquePayload;
    }

    // Passing the tail through is neutral. Closing it is idempotent.
    // A surviving insertion must follow every aliased close on a normal
    // path: LifetimeFrame.access guards every use during a live interval.
    // Never choose between competing retained versions by argument order.
    fn mergePopulation(self: *const EffectSummary, allocator: std.mem.Allocator, plan: *BindingPlan, binding: []const u32, a: usize, b: usize) !void {
        const root = binding[a];
        const width = PopulationHeader.witnesses;
        if (root < width or a < width or b < width or a + 1 >= binding.len or b + 1 >= binding.len)
            return error.InvalidInterface;
        for (binding[a - width .. a + 2], binding[b - width .. b + 2], root - width..) |x, y, actual|
            if (x != actual or y != actual) return error.InvalidInterface;
        const group = for (plan.shared.items) |*entry| {
            if (entry.root == root) break entry;
        } else create: {
            const entry = try plan.shared.addOne(allocator);
            entry.* = .{ .root = root, .producer = a };
            break :create entry;
        };
        if (!self.has_normal_exit) return;
        const left = try self.retention(group.producer);
        const right = try self.retention(b);
        if (left == .retained and right == .retained) return error.UnsupportedOpaquePayload;
        if (left == .framed or right == .retained) group.producer = b;
    }

    const CallBinding = struct {
        domain_frame: bool = false,
        population_names: ?InvocationNames = null,
        shared: []SharedPopulation = &.{},
        openings: []const Opening = &.{},
        worker: ?FunctionId = null,
        input_count: usize,
        diagnostic: ?DiagnosticId,
        origins: []const ?Selection = &.{},

        const Issued = struct { id: Id, worker: FunctionId };

        // Bind exactly the primitive's result producer. All aliases of
        // this term (including pending loans) see the same specialization.
        fn issuedReceipt(self: CallBinding, source: *const EffectSummary) !?Issued {
            const worker = self.worker orelse return null;
            if (!source.has_normal_exit) return null;
            var result: ?Issued = null;
            for (source.ports[self.input_count..], self.input_count..) |property, port| {
                if (property.kind != .execution_receipt) continue;
                const id = source.outputs.items[port];
                const term = source.nodes.items[@intFromEnum(id)];
                if (result != null or term != .fresh_receipt or term.fresh_receipt.worker != null) return error.InvalidInterface;
                result = .{ .id = id, .worker = worker };
            }
            return result orelse error.InvalidInterface;
        }

        fn origin(self: CallBinding, port: usize) ?Selection {
            return if (port < self.origins.len) self.origins[port] else null;
        }
    };

    /// The caller can keep a private snapshot unconditionally. Keeping
    /// a borrowed place unchanged requires proof on every normal edge.
    pub const BoundaryOutput = union(enum) { publish, private_snapshot, preserve: DiagnosticId };

    const BoundaryProjection = struct {
        producers: []const u32,
        framed: []const BoundaryOutput,
        dead: ?std.DynamicBitSetUnmanaged = null,

        fn output(self: BoundaryProjection, port: usize) BoundaryOutput {
            return if (port < self.framed.len) self.framed[port] else .publish;
        }
    };

    fn composeTerms(self: *const EffectSummary, allocator: std.mem.Allocator, ports: []const Property, substitution: ?[]const u32, prefix: ?*const EffectSummary, diagnostics: ?DiagnosticBinding, projection: ?BoundaryProjection, live: ?std.DynamicBitSetUnmanaged, call: ?CallBinding) !EffectSummary {
        var builder = try Builder.init(allocator, ports, prefix);
        errdefer builder.effect.deinit(allocator);
        defer builder.deinitScratch(allocator);
        builder.effect.checks_only = true;
        if (prefix) |effect| try builder.openPrefix(allocator, effect);
        try self.extendTerms(allocator, &builder, substitution, diagnostics, projection, live, call);
        return builder.seal(allocator);
    }

    // The callee is immutable. Its inputs are bound to one version of
    // the active caller, even when two result ports alias input storage.
    fn extendTerms(self: *const EffectSummary, allocator: std.mem.Allocator, builder: *Builder, substitution: ?[]const u32, diagnostics: ?DiagnosticBinding, projection: ?BoundaryProjection, live: ?std.DynamicBitSetUnmanaged, call: ?CallBinding) !void {
        try builder.flush(allocator);
        if (!builder.effect.has_normal_exit) return;
        builder.advance();
        const ports = builder.effect.ports;
        const entry = if (builder.previous.items.len == 0) null else builder.previous.items;
        var imported = try builder.copyTerms(allocator, self, substitution, entry, if (live) |mask| .{ .live = mask } else null, call);
        defer imported.deinit(allocator);
        try imported.connectEntries(builder, allocator, entry);
        _ = try imported.reduce(builder, allocator);
        builder.diagnostic_binding = diagnostics;
        defer builder.diagnostic_binding = null;
        if (!try imported.recordChecks(builder, allocator, self, .{
            .openings = if (call) |bound| bound.openings else &.{},
            .supplied = call != null and call.?.population_names != null,
            .shared = if (call) |bound| bound.shared else &.{},
            .binding = substitution,
        })) return builder.stop();
        if (!self.has_normal_exit) {
            if (call) |options| if (options.origins.len != 0) {
                if (!try self.bindLifetimes(allocator, substitution.?, options, builder, &imported))
                    return builder.stop();
            };
            return builder.stop();
        }
        builder.diagnostic_binding = null;
        builder.effect.checks_only = self.checks_only and builder.effect.checks_only;
        if (substitution == null or projection != null) {
            builder.effect.outputs.clearRetainingCapacity();
            // A projection is injective. Unlike an arbitrary call binding it
            // cannot introduce new aliases or merge two formal updates.
            for (0..ports.len) |to| {
                const from = if (projection) |p| p.producers[to] else to;
                if (projection) |p| if (p.dead) |dead| if (dead.isSet(from)) {
                    const missing: Node = switch (self.ports[from].kind) {
                        .reference_origin, .generation_snapshot => .absent_observation,
                        .acquisition_origin => .absent_receipt,
                        .local_control, .variant_tag, .backing_valid => .{ .constant = false },
                        else => return error.InvalidInterface,
                    };
                    try builder.appendOutput(allocator, try builder.intern(allocator, missing));
                    continue;
                };
                const frame: BoundaryOutput = if (projection) |p| p.output(from) else .publish;
                if (frame == .preserve and !self.exitPreservesEntry(from)) {
                    // A direct change cannot be hidden. The all-miss
                    // path of a reflected write leaves this place intact.
                    var writes = self.reflections(from) orelse return error.ObservableInput;
                    while (writes.next()) |writer| {
                        const other = substitution.?[writer];
                        if (other >= ports.len) return error.ObservableInput;
                        const coordinates = try builder.effect.portIndex(allocator, &builder.scratch_index);
                        if (!try builder.requireSeparate(allocator, coordinates, .{ ports[to], ports[other] }, .identity, frame.preserve))
                            return builder.stop();
                    }
                }
                const value = if (frame != .publish)
                    try builder.intern(allocator, .{ .input = @intCast(to) })
                else
                    imported.root(self.outputs.items[from]);
                try builder.appendOutput(allocator, value);
            }
            return;
        }
        const binding = substitution.?;
        if (call) |results| {
            for (self.ports[results.input_count..], binding[results.input_count..]) |formal, actual| {
                if (formal.kind != .acquisition_origin) continue;
                const origin = results.diagnostic orelse return error.MissingResultVacancyDiagnostic;
                const kinds = [_]Property.Kind{ .backing_valid, .occupancy, .custody };
                var terms: [kinds.len]Id = undefined;
                const coordinates = try builder.effect.portIndex(allocator, &builder.scratch_index);
                for (kinds, &terms) |kind, *term| {
                    const port = coordinates.get(.{ .region = ports[actual].region, .kind = kind }) orelse return error.InvalidInterface;
                    term.* = try builder.callEntry(allocator, port);
                }
                if (!try builder.requireVacantStorage(allocator, terms[0], terms[1], terms[2], origin))
                    return builder.stop();
                if (results.origins.len != 0 and
                    !try builder.requireSeparateBacking(allocator, &imported, results.origins, actual, origin))
                    return builder.stop();
            }
        }
        // Stage simultaneous updates in actual coordinates. The number of
        // candidates is bounded by the callee interface, even in a wide frame.
        var exits: std.AutoArrayHashMapUnmanaged(u32, Id) = .empty;
        defer exits.deinit(allocator);
        stage: for (binding, self.outputs.items, 0..) |port, output, formal| {
            if (absentBinding(port) or port == discarded_result or port == symbolic_storage or boundControl(port) != null) continue;
            // A bound entry supplies a view for the callee. Never install
            // that view as the physical region's unchanged post-state.
            if (call != null and call.?.origin(formal) != null and (self.exitPreservesEntry(formal) or self.reflectsWrites(formal))) continue;
            // The token is the sole writer of the derived occupancy.
            if (self.ports[formal].kind == .occupancy and ports[port].kind == .value_custody) continue;
            if (self.ports[formal].kind == .generation_snapshot and ports[port].kind == .generation) continue;
            // Input exits precede result installation. Returning into a
            // moved argument is legal only if that argument left it vacant.
            const kind = self.ports[formal].kind;
            if (call) |results| {
                if (formal >= results.input_count and (kind == .value_custody or kind.isReceipt())) {
                    const previous = exits.get(port) orelse try builder.callEntry(allocator, port);
                    const diagnostic = results.diagnostic orelse return error.MissingResultVacancyDiagnostic;
                    if (!try builder.checkAvailability(allocator, previous, kind, false, diagnostic))
                        return builder.stop();
                }
            }
            if (call) |context| for (context.shared) |group| {
                if (group.frames(port, formal)) continue :stage;
            };
            var candidate = try builder.reduceDecisionRoot(allocator, imported.root(output));
            if (kind == .remainder and call != null and call.?.shared.len != 0)
                candidate = try afterExhaustion(allocator, builder, candidate);
            // An exact place can still be reached through a bounded
            // observation. Validate its physical post-value only after
            // the caller has resolved the alias decisions.
            if (call != null and call.?.origin(formal) != null and !kind.isGrant() and
                !self.reflectsWrites(formal) and !self.acceptsSelectedExit(formal, candidate, builder.effect.nodes.items))
                return error.UnsupportedBody;
            // A field and a direct borrow can name the same physical
            // input. As with copied observations, forwarding the entry
            // cannot erase a write, and two real updates must agree.
            const field = call != null and formal < call.?.input_count and
                (ports[port].kind == .value_generation or ports[port].kind == .value_custody);
            if (field or ports[port].kind == .generation_snapshot or ports[port].kind == .reference_origin) {
                const node = self.nodes.items[@intFromEnum(output)];
                if (node == .input and node.input == formal) continue;
                if (exits.get(port)) |previous| {
                    // Repeating the same bounded post-value is a single
                    // write when its referent is exact. Do not equate two
                    // unknown positions just because their bounds agree.
                    if (previous == candidate) {
                        const value = builder.effect.nodes.items[@intFromEnum(candidate)];
                        if (value == .restricted and !builder.unresolved(value.restricted[0])) continue;
                    }
                    const same = try builder.reduceIdentityCheck(allocator, previous, candidate);
                    if (same != .yes) return if (field) error.UnsupportedProjection else error.ConflictingObservationUpdates;
                }
            }
            try exits.put(allocator, port, candidate);
        }
        // Lifetime restrictions extend the caller's write frontier even
        // when all its places already appear in the callee's interface.
        const views = call != null and call.?.origins.len != 0;
        if (!self.checks_only and (views or exits.count() != ports.len)) {
            for (binding, 0..) |port, formal| {
                if (absentBinding(port) or port == discarded_result or boundControl(port) != null or port == symbolic_storage or ports[port].storageKind() == null or self.ports[formal].kind == .generation_snapshot) continue;
                const exit = exits.get(port) orelse continue;
                if (self.exitPreservesEntry(formal)) continue;
                // A conditional reflection of another output is not a
                // second write. Its producer already reaches every alias.
                if (self.reflections(formal)) |chain| {
                    var writes = chain;
                    while (writes.next()) |producer| {
                        if (binding[producer] >= ports.len) break;
                    } else continue;
                }
                try builder.write(allocator, port, ports[port].kind, exit);
            }
        }
        const SelectedWrite = struct { property: Property, location: Id, member: ?*const Member, value: Id };
        var selected_writes: std.ArrayList(SelectedWrite) = .empty;
        defer selected_writes.deinit(allocator);
        if (views) {
            const options = call.?;
            builder.diagnostic_binding = diagnostics;
            if (!try self.bindLifetimes(allocator, binding, options, builder, &imported))
                return builder.stop();
            builder.diagnostic_binding = null;
            const coordinates = &builder.effect.interface_owner.?.coordinates.?;
            for (options.origins, 0..) |maybe_origin, formal| {
                const origin = maybe_origin orelse continue;
                if (binding[formal] != symbolic_storage or self.exitPreservesEntry(formal) or self.reflectsWrites(formal)) continue;
                const property = self.ports[formal];
                // Equal post-values commute. Distinct writes that might
                // collide need an order beyond these reduced exits.
                // A separation check already composed above excludes a
                // collision on every normal return, even after rebinding.
                for (self.ports, 0..) |other, ordinal| {
                    if (other.sharesFrontier(property) and self.outputs.items[ordinal] != self.outputs.items[formal] and
                        !self.exitPreservesEntry(ordinal) and !self.reflectsWrites(ordinal) and
                        !self.distinctOnReturn(formal, ordinal)) return error.UnsupportedBody;
                }
                if (origin.through != null) return error.UnsupportedProjection;
                const source = coordinates.get(origin.origin) orelse return error.InvalidInterface;
                const location = builder.previous.items[source];
                const value = try builder.reduceDecisionRoot(allocator, imported.root(self.outputs.items[formal]));
                try selected_writes.append(allocator, .{
                    .property = property,
                    .location = location,
                    .member = origin.member,
                    .value = value,
                });
            }
        }
        // Direct, independent outputs are ordinary simultaneous writes.
        // An indirect write or a reflected update widens the frontier.
        if (selected_writes.items.len == 0 and builder.writes.count() == 0) direct: {
            for (exits.keys()) |port| if (!Builder.independent(ports[port])) break :direct;
            for (exits.keys(), exits.values()) |port, value|
                try builder.write(allocator, port, ports[port].kind, value);
            return builder.commitWrites(allocator);
        }
        builder.effect.outputs.clearRetainingCapacity();
        var selection_cache: std.AutoHashMapUnmanaged(Id, Id) = .empty;
        defer selection_cache.deinit(allocator);
        for (ports, 0..) |property, index| {
            // Read final grants through the same frontier as unbound
            // aliases. An unchanged or reflected exit cannot undo a hold.
            const staged = views and property.kind == .authority and builder.write_order.get(.authority).first != null;
            var output = (if (staged) null else exits.get(@intCast(index))) orelse build: {
                const port = std.math.cast(u32, index) orelse return error.GraphTooLarge;
                const base = if (entry) |versions| versions[index] else null;
                break :build try builder.readFrom(allocator, port, ports, base);
            };
            for (selected_writes.items) |write| {
                const coordinates = &builder.effect.interface_owner.?.coordinates.?;
                // Resolve the write at its source place. A destination
                // can expose that same state under a different layout.
                // A detached observation has a backing bit but no place.
                if (write.property.kind == property.kind) {
                    if (write.member == null and !coordinates.contains(.{ .region = property.region, .kind = .generation })) continue;
                } else if (!write.property.sharesFrontier(property)) continue;
                output = try mapTerms(builder, allocator, write.location, StorageSelection{
                    .member = write.member,
                    .selection = .{ .write = .{ .kind = write.property.kind, .destination = @intCast(index), .value = write.value } },
                    .versions = builder.previous.items,
                    .coordinates = coordinates,
                    .missing = output,
                    .require_storage = true,
                }, &selection_cache);
                selection_cache.clearRetainingCapacity();
            }
            try builder.appendOutput(allocator, output);
        }
        // A stored observation has no independent backing bit. When
        // installed into a detached value, select that bit from the
        // reaching storage versions, never from the previous occupant.
        if (call != null) {
            for (ports, 0..) |property, actual| {
                if (property.kind != .reference_origin) continue;
                if (!exits.contains(@intCast(actual)) and (entry == null or
                    builder.effect.outputs.items[actual] == entry.?[actual])) continue;
                const coordinates = try builder.effect.portIndex(allocator, &builder.scratch_index);
                const region = ports[actual].region;
                if (coordinates.contains(.{ .region = region, .kind = .generation })) continue;
                const backing = coordinates.get(.{ .region = region, .kind = .backing_valid }) orelse continue;
                if (exits.contains(backing)) continue;
                const outputs = builder.effect.outputs.items;
                const validity = try mapTerms(builder, allocator, outputs[actual], StorageSelection{
                    .selection = .{ .read = .backing_valid },
                    .versions = outputs,
                    .coordinates = coordinates,
                    .missing = .no,
                }, &selection_cache);
                selection_cache.clearRetainingCapacity();
                outputs[backing] = validity;
                try builder.reduceBounds(allocator, backing);
            }
        }
        return;
    }

    /// One worklist for the support of an observation. A projection
    /// depends on both field and container but borrows the container's
    /// grant. Changing its contents affects just the field. Control and
    /// alias predicates select dependencies, they are not dependencies.
    const LifetimeSupport = struct {
        pending: std.AutoArrayHashMapUnmanaged(Id, void) = .empty,
        index: usize = 0,

        fn deinit(self: *LifetimeSupport, allocator: std.mem.Allocator) void {
            self.pending.deinit(allocator);
        }

        fn add(self: *LifetimeSupport, allocator: std.mem.Allocator, id: Id) !void {
            try self.pending.put(allocator, id, {});
        }

        fn next(self: *LifetimeSupport, allocator: std.mem.Allocator, builder: *const Builder, role: enum { grant, observation, contents }) !?Node {
            while (self.index < self.pending.count()) {
                const id = self.pending.keys()[self.index];
                self.index += 1;
                const node = builder.effect.nodes.items[@intFromEnum(id)];
                if (role == .observation) {
                    if (node == .column) {
                        try self.add(allocator, node.column[0]);
                        if (node.column[1] != .no) try self.add(allocator, node.column[1]);
                        continue;
                    }
                    if (node == .product) {
                        try self.add(allocator, node.product.parts[1]);
                        if (node.product.kind == .reference_origin) try self.add(allocator, node.product.parts[0]);
                        continue;
                    }
                    if (id == .no) continue;
                    if (node == .input and builder.effect.ports[node.input].kind == .remainder) {
                        // A residual may still hide any supplied capture.
                        // Traversal is set-based, so the equation's own
                        // tail does not re-enter it. Exhaustion cuts the link.
                        for (builder.effect.checks.items) |check| {
                            if (check.use != .supply) continue;
                            const population = check.other.?;
                            if ((try builder.effect.populationExtent(population)).entry == node.input)
                                try self.add(allocator, population);
                        }
                        continue;
                    }
                }
                if (role != .grant and node == .select) {
                    const chosen = builder.followKnownDecision(id);
                    if (chosen != id) {
                        try self.add(allocator, chosen);
                        continue;
                    }
                }
                if (role == .contents) {
                    if (TargetRole.contents.parent(node)) |target| {
                        try self.add(allocator, target);
                        continue;
                    }
                    if (node != .select) return node;
                }
                if (role == .grant) {
                    if (node == .draw or node == .product or node == .member) return error.UnsupportedInheritedAccess;
                    if (node == .projected) {
                        try self.add(allocator, node.projected[1]);
                        continue;
                    }
                }
                const parts = node.operands();
                if (parts[0] == null) return node;
                for (parts) |part| if (part) |child| try self.add(allocator, child);
            }
            return null;
        }
    };

    // The caller can supply a restriction unknown to the lender. Check
    // the frame even on terminal paths. A returned suspension protects
    // each bound with the same receipt, without lending its contents.
    fn bindLifetimes(self: *const EffectSummary, allocator: std.mem.Allocator, binding: []const u32, call: CallBinding, builder: *Builder, imported: *const Builder.TermCopy) !bool {
        const coordinates = &builder.effect.interface_owner.?.coordinates.?;
        var scratch: ?Coordinates = null;
        defer if (scratch) |*index| index.deinit(allocator);
        for (call.origins, 0..) |maybe_source, formal| {
            const source = maybe_source orelse continue;
            if (self.ports[formal].kind != .authority) continue;
            const pending = self.has_normal_exit and try self.selectsGrant(allocator, self.outputs.items[formal], null);
            // A helper can lend and complete before it returns, or never
            // return. Retirement alone does not start a loan.
            const read = (try self.portIndex(allocator, &scratch)).get(.{ .region = self.ports[formal].region, .kind = .read_authority });
            const lending: ?Check = for (self.checks.items) |check| {
                if (check.use == .lend and read != null and try self.selectsGrant(allocator, check.operand, read))
                    break check;
            } else null;
            if (lending == null and !pending) continue;
            const port = coordinates.get(source.origin) orelse return error.InvalidInterface;
            if (binding[formal] >= builder.effect.ports.len) {
                const holder = builder.effect.nodes.items[@intFromEnum(builder.previous.items[port])];
                if (holder == .draw) return builder.distinguish(holder.draw);
                return error.UnsupportedInheritedAccess;
            }
            const target = builder.effect.ports[binding[formal]].region;
            // Each reaching view has this same grant holder. Only the
            // other leaves can add lifetime duties. A join protects their
            // union, without enumerating paths or duplicating a shared DAG.
            var support: LifetimeSupport = .{};
            defer support.deinit(allocator);
            try support.add(allocator, builder.previous.items[port]);
            while (try support.next(allocator, builder, .grant)) |node| {
                const anchor = selectedStorageRegion(builder.effect.ports, coordinates, node) orelse return error.UnsupportedInheritedAccess;
                if (anchor == target) continue;
                const holder = coordinates.get(.{ .region = anchor, .kind = .authority }) orelse return error.UnsupportedInheritedAccess;
                // A hidden dependency must stay in the frame. An
                // alias writable by this callee would require an
                // ordering proof even if it joins before returning.
                for (binding[0..call.input_count], 0..) |actual, input| {
                    if (input == formal or self.ports[input].kind != .authority or absentBinding(actual) or
                        try self.preservesGrant(allocator, input, .lifetime)) continue;
                    if (actual >= builder.effect.ports.len) return error.UnsupportedInheritedAccess;
                    if (builder.known_alias.relation(anchor, builder.effect.ports[actual].region, .overlap) == false) continue;
                    const requirement = lending orelse return error.UnsupportedInheritedAccess;
                    const site = requirement.origin orelse return error.InvalidInterface;
                    if (!try builder.requireSeparate(allocator, coordinates, .{ builder.effect.ports[holder], builder.effect.ports[actual] }, .overlap, site)) return false;
                }
                if (!pending) continue;
                var previous = try builder.readFrom(allocator, holder, builder.effect.ports, builder.previous.items[holder]);
                var grant = self.outputs.items[formal];
                while (self.nodes.items[@intFromEnum(grant)] == .suspended) {
                    const loan = self.nodes.items[@intFromEnum(grant)].suspended;
                    previous = try builder.intern(allocator, .{ .suspended = .{
                        .parts = .{ previous, imported.root(loan.parts[1]) },
                        .until = loan.until,
                        .lifetime_only = true,
                    } });
                    grant = loan.parts[0];
                }
                if (try self.selectsGrant(allocator, grant, null)) return error.UnsupportedInheritedAccess;
                if (grant != self.outputs.items[formal]) try builder.write(allocator, holder, .authority, previous);
            }
        }
        return true;
    }

    fn sameInterface(left: []const Property, right: []const Property) bool {
        if (left.len != right.len) return false;
        if (left.ptr == right.ptr) return true;
        for (left, right) |a, b|
            if (!std.meta.eql(a, b)) return false;
        return true;
    }

    fn checkInterface(first: *const EffectSummary, second: *const EffectSummary) !void {
        if (!sameInterface(first.ports, second.ports)) return error.InvalidInterface;
    }

    fn excludesSuccessor(first: *const EffectSummary, second: *const EffectSummary) bool {
        // A prefix failure must survive even if the successor is disabled.
        if (first.checks.items.len != 0 or second.checks.items.len == 0) return false;
        const guard = second.checks.items[0];
        if (guard.origin != null or guard.other != null) return false;
        return switch (second.nodes.items[@intFromEnum(guard.operand)]) {
            .constant => |value| value != guard.expected,
            .input => |port| first.outputs.items[port] == (if (guard.expected) Id.no else Id.yes),
            .ambient, .dependent, .restricted, .borrowed, .projected, .suspended, .lifetime_root, .interior, .storage_identity, .fresh, .fresh_receipt, .fresh_custody, .select, .vacant_custody, .absent_observation, .absent_receipt, .product, .member, .draw, .column => false,
        };
    }

    // The positional interface and its alias predicates are shared by
    // both operands. All suffix reads see the same prefix output vector.
    pub fn then(first: *const EffectSummary, allocator: std.mem.Allocator, second: *const EffectSummary) !EffectSummary {
        try first.checkInterface(second);
        return first.thenCompatible(allocator, second, null);
    }

    fn thenCompatible(first: *const EffectSummary, allocator: std.mem.Allocator, second: *const EffectSummary, diagnostics: ?DiagnosticBinding) !EffectSummary {
        if (first.identity and second.owner != null and diagnostics == null) return second.share();
        // Sealed publications have either a complete exit vector or no normal exit.
        const terminal = !first.has_normal_exit;
        if (first.owner != null and (second.identity or terminal or first.provesChecks(second))) return first.share();
        return second.composeTerms(allocator, first.ports, null, first, diagnostics, null, null, null);
    }

    const EffectKey = struct { hash: u64, collision: usize = 0 };
    const EffectIndex = std.AutoHashMapUnmanaged(EffectKey, usize);

    // Project the same saved term for three different questions. A
    // restricted view still names the target. An owned field has its
    // own version and custody, but borrows the enclosing grant. A plain
    // interior only identifies that grant, never a replaceable value.
    const TargetRole = enum {
        identity,
        contents,
        grant,

        // A position never inherits the identity or contents of its
        // backing. Its conflict footprint follows the enclosing grant
        // until an actual partition is represented.
        fn parent(role: TargetRole, node: Node) ?Id {
            return switch (node) {
                .restricted => |parts| parts[0],
                .projected => |parts| switch (role) {
                    .identity => null,
                    .contents => parts[0],
                    .grant => parts[1],
                },
                .interior, .borrowed, .dependent => if (role == .grant) node.operands()[0] else null,
                else => null,
            };
        }
    };

    fn storageTarget(self: *const EffectSummary, id: Id, role: TargetRole) Id {
        var current = id;
        while (role.parent(self.nodes.items[@intFromEnum(current)])) |base| current = base;
        return current;
    }

    fn selectedStorageRegion(ports: []const Property, coordinates: *const Coordinates, node: Node) ?u32 {
        const port = switch (node) {
            .input, .storage_identity => |port| port,
            else => return null,
        };
        const origin = ports[port];
        if ((origin.kind != .reference_origin and !(node == .storage_identity and origin.kind == .generation)) or
            !coordinates.contains(.{ .region = origin.region, .kind = .generation })) return null;
        return origin.region;
    }

    // A write can have an exact destination even when the argument
    // must keep its own lifetime restrictions on entry. Sharing or an
    // opaque selection still cannot be substituted by a plain place.
    const Target = struct {
        region: u32,
        kind: Property.Kind = .generation,
        bounded: bool,

        // A selected field has two physical components. Reading occupancy
        // tests its custody token together with the enclosing position.
        fn fieldComponent(kind: Property.Kind) ?Property.Kind {
            return switch (kind) {
                .generation => .value_generation,
                .custody, .occupancy => .value_custody,
                else => null,
            };
        }

        fn component(self: Target, kind: Property.Kind) ?Property {
            return .{ .region = self.region, .kind = if (self.kind == .value_generation)
                fieldComponent(kind) orelse return null
            else
                kind };
        }

        fn position(self: Target) Property {
            return .{ .region = self.region, .kind = self.kind };
        }
    };

    fn selectedPosition(ports: []const Property, coordinates: *const Coordinates, node: Node) ?Property {
        if (node == .storage_identity and ports[node.storage_identity].kind == .value_generation)
            return ports[node.storage_identity];
        return .{ .kind = .generation, .region = selectedStorageRegion(ports, coordinates, node) orelse return null };
    }

    fn selectedStorage(self: *const EffectSummary, allocator: std.mem.Allocator, origin: Property, role: TargetRole) !?Target {
        if (origin.kind != .reference_origin) return error.InvalidProperty;
        if (!self.has_normal_exit) return null;
        const owner = self.interface_owner orelse return error.InvalidInterface;
        if (owner.coordinates == null)
            owner.coordinates = try indexPorts(owner.lifetime.allocator, self.ports);
        const coordinates = &owner.coordinates.?;
        const port = coordinates.get(origin) orelse return error.InvalidInterface;
        return self.uniqueTarget(allocator, coordinates, self.outputs.items[port], role);
    }

    fn uniqueTarget(self: *const EffectSummary, allocator: std.mem.Allocator, coordinates: *const Coordinates, root: Id, role: TargetRole) !?Target {
        const target = self.storageTarget(root, role);
        const node = self.nodes.items[@intFromEnum(target)];
        if (node != .select) {
            const place = selectedPosition(self.ports, coordinates, node) orelse return null;
            return .{ .region = place.region, .kind = place.kind, .bounded = target != root };
        }

        var visited: std.AutoHashMapUnmanaged(Id, void) = .empty;
        defer visited.deinit(allocator);
        var pending: std.ArrayList(Id) = .empty;
        defer pending.deinit(allocator);
        try pending.append(allocator, root);
        var position: ?Property = null;
        var bounded = false;
        while (pending.pop()) |id| {
            const entry = try visited.getOrPut(allocator, id);
            if (entry.found_existing) continue;
            const actual = self.storageTarget(id, role);
            bounded = bounded or actual != id;
            const candidate = self.nodes.items[@intFromEnum(actual)];
            if (candidate == .select) {
                try pending.appendSlice(allocator, &.{ candidate.select.value, candidate.select.fallback });
            } else {
                const leaf = selectedPosition(self.ports, coordinates, candidate) orelse return null;
                if (position != null and !std.meta.eql(position.?, leaf)) return null;
                position = leaf;
            }
        }
        const place = position orelse return null;
        return .{ .region = place.region, .kind = place.kind, .bounded = bounded };
    }

    // Distribute projection over the existing decision DAG. Each part
    // stays correlated without enumerating paths or allocating ports.
    const Projection = struct {
        kind: std.meta.Tag(Node),
        index: ?u1,

        // Use the first constructor only to choose the rule. Mapping a
        // component verifies that every reaching arm has that constructor.
        fn shape(builder: *const Builder, value: Id) std.meta.Tag(Node) {
            var id = builder.followKnownDecision(value);
            while (true) {
                const node = builder.effect.nodes.items[@intFromEnum(id)];
                if (node != .select) return std.meta.activeTag(node);
                id = builder.followKnownDecision(node.select.value);
            }
        }

        fn descend(_: Projection, node: Node) bool {
            return node == .select;
        }

        fn map(self: Projection, builder: *Builder, allocator: std.mem.Allocator, node: Node) !Id {
            if (node != self.kind) return error.UnsupportedInheritedAccess;
            if (self.index) |index| return node.operands()[index] orelse error.UnsupportedInheritedAccess;
            // Scratch comparison key only. Event names share the fresh
            // namespace and are never published as storage generations.
            if (node != .dependent) return error.UnsupportedInheritedAccess;
            return builder.intern(allocator, .{ .fresh = node.dependent.name });
        }

        fn component(builder: *Builder, allocator: std.mem.Allocator, value: Id, kind: std.meta.Tag(Node), index: ?u1) !Id {
            const projection: Projection = .{ .kind = kind, .index = index };
            const node = builder.effect.nodes.items[@intFromEnum(builder.followKnownDecision(value))];
            if (node != .select) return projection.map(builder, allocator, node);
            var cache: std.AutoHashMapUnmanaged(Id, Id) = .empty;
            defer cache.deinit(allocator);
            return mapTerms(builder, allocator, value, projection, &cache);
        }
    };

    const StorageSelection = struct {
        const Operation = union(enum) { read: Property.Kind, identity, containing_storage, write: struct { kind: Property.Kind, destination: u32, value: Id } };

        selection: Operation,
        member: ?*const Member = null,
        versions: ?[]const Id = null,
        coordinates: *const Coordinates,
        missing: ?Id,
        require_storage: bool = false,
        checked_inputs: ?[]const u32 = null,

        fn readPath(builder: *Builder, allocator: std.mem.Allocator, coordinates: *const Coordinates, versions: ?[]const Id, source: Selection, operation: Operation) !Id {
            var path = source;
            var query: StorageSelection = .{
                .selection = .{ .read = .reference_origin },
                .versions = versions,
                .coordinates = coordinates,
                .missing = null,
            };
            const port = coordinates.get(source.origin) orelse return error.InvalidInterface;
            var location = if (source.origin.kind == .generation)
                try builder.intern(allocator, .{ .storage_identity = port })
            else
                try query.readPort(builder, allocator, port);
            while (path.nextLoad()) |step| {
                query.member = step;
                location = try query.at(builder, allocator, location);
            }
            // The final field lives inside this container. All earlier
            // pointer loads still determine which container that is.
            query.member = if (operation == .containing_storage) null else path.member;
            query.selection = operation;
            return query.at(builder, allocator, location);
        }

        fn descend(_: StorageSelection, node: Node) bool {
            return node == .select;
        }

        // An operand inside a bound can itself be conditional. Use the
        // same decision substitution at every depth of the observation.
        fn at(self: StorageSelection, builder: *Builder, allocator: std.mem.Allocator, term: Id) anyerror!Id {
            const node = builder.effect.nodes.items[@intFromEnum(builder.followKnownDecision(term))];
            if (node != .select and node != .draw) return self.map(builder, allocator, node);
            var resolved: std.AutoHashMapUnmanaged(Id, Id) = .empty;
            defer resolved.deinit(allocator);
            return mapTerms(builder, allocator, term, self, &resolved);
        }

        // A borrow supplies occupancy only for its selected slot. Follow
        // the target through any intervening bounds. Each anchor is read
        // independently, without inheriting the occupancy promise.
        fn readBound(self: StorageSelection, builder: *Builder, allocator: std.mem.Allocator, node: Node, occupied: bool) anyerror!Id {
            const kind = self.selection.read;
            const slot = node == .dependent;
            const loan = occupied or node == .borrowed;
            const pair = node.operands();
            const base = builder.effect.nodes.items[@intFromEnum(pair[0].?)];
            switch (kind) {
                .backing_valid => {},
                .generation, .read_authority, .occupancy => if (slot and !loan) return error.UnsupportedInheritedAccess,
                .authority => if ((slot and !loan) or (node == .borrowed and !node.borrowed.writable)) return error.UnsupportedInheritedAccess,
                .custody => if (loan or slot) return error.UnsupportedInheritedAccess,
                else => return error.UnsupportedInheritedAccess,
            }
            if (slot and kind == .occupancy) return .yes;
            const target = if (loan and !slot) switch (base) {
                .dependent, .restricted, .borrowed => try self.readBound(builder, allocator, base, true),
                else => return error.UnsupportedInheritedAccess,
            } else try self.at(builder, allocator, pair[0].?);
            if (kind != .generation and kind != .backing_valid) return target;
            // Only the target needs physical provenance. Its lifetime can
            // depend on ordinary lexical storage or on another observation.
            var bound = self;
            bound.checked_inputs = null;
            const anchor = try bound.at(builder, allocator, pair[1].?);
            if (kind == .backing_valid) return builder.intern(allocator, .{ .restricted = .{ target, anchor } });
            var version = node;
            version.operandPtr(0).* = target;
            version.operandPtr(1).* = anchor;
            return builder.intern(allocator, version);
        }

        fn readPort(self: StorageSelection, builder: *Builder, allocator: std.mem.Allocator, port: u32) !Id {
            if (self.versions) |versions| return versions[port];
            return builder.read(allocator, port, builder.effect.ports);
        }

        fn map(self: StorageSelection, builder: *Builder, allocator: std.mem.Allocator, node: Node) anyerror!Id {
            const selection = self.selection;
            const coordinates = self.coordinates;
            const missing = self.missing;
            // Passing an observation through a call never selects its
            // contents. Preserve the entire term, including both halves
            // of a projected identity, until a consumer asks for access.
            if (self.member == null and selection == .identity and self.checked_inputs == null and !self.require_storage) switch (node) {
                .dependent, .restricted, .projected, .borrowed, .lifetime_root, .interior => return builder.intern(allocator, node),
                else => {},
            };
            // Use the same projection for direct, conditional and
            // call-bound locations. Validation still sees the whole view.
            if (self.member != null or selection == .write or selection == .containing_storage) {
                const role: TargetRole = if (selection == .containing_storage) .grant else .contents;
                if (role.parent(node)) |base| return self.at(builder, allocator, base);
            }
            if (self.member) |member| {
                const location = selectedPosition(builder.effect.ports, coordinates, node) orelse return error.UnsupportedProjection;
                const kind: Property.Kind = switch (selection) {
                    .read => |kind| kind,
                    .identity => .value_generation,
                    .write => |write| write.kind,
                    else => return error.UnsupportedProjection,
                };
                const property = member.resolve(location, kind) orelse return error.UnsupportedProjection;
                const port = coordinates.get(property) orelse return error.InvalidInterface;
                if (selection == .write) {
                    if (property.kind != kind) return error.UnsupportedProjection;
                    return if (port == selection.write.destination) selection.write.value else missing.?;
                }
                if (selection == .identity or (kind == .reference_origin and property.kind == .generation))
                    return builder.intern(allocator, .{ .storage_identity = port });
                return self.readPort(builder, allocator, port);
            }
            if (node == .restricted) {
                if (selection == .read and selection.read == .reference_origin) return builder.intern(allocator, node);
                if (selection != .read) return error.UnsupportedInheritedAccess;
                return self.readBound(builder, allocator, node, false);
            }
            if (node == .dependent or node == .borrowed) {
                // A plain assignment preserves the occupied element.
                // Its postcondition cannot initialize the backing or
                // any other position. Access is checked before commit.
                if (selection == .write and node == .borrowed and node.borrowed.writable and
                    selection.write.kind == .occupancy and selection.write.value == .yes)
                    return missing.?;
                if (self.checked_inputs != null or self.require_storage or selection != .read) return error.UnsupportedInheritedAccess;
                return self.readBound(builder, allocator, node, false);
            }
            if (node == .projected) {
                if (self.checked_inputs != null) return error.UnsupportedProjection;
                const field = node.projected[0];
                const parent = node.projected[1];
                if (selection != .read) return error.UnsupportedProjection;
                const child_kind: Property.Kind = switch (selection.read) {
                    .authority, .read_authority, .backing_valid => return self.at(builder, allocator, parent),
                    .custody, .value_custody, .value_generation => {
                        var child = self;
                        child.selection = .{ .read = if (selection.read == .value_generation) .value_generation else .value_custody };
                        return child.at(builder, allocator, field);
                    },
                    else => Target.fieldComponent(selection.read) orelse return error.UnsupportedProjection,
                };
                var child = self;
                child.selection = .{ .read = child_kind };
                return builder.intern(allocator, .{ .projected = .{
                    try child.at(builder, allocator, field),
                    try self.at(builder, allocator, parent),
                } });
            }
            if (node == .interior or node == .lifetime_root) {
                if (self.checked_inputs != null or self.require_storage) return error.UnsupportedInheritedAccess;
                switch (selection) {
                    .read => |kind| switch (kind) {
                        .generation, .backing_valid => {},
                        .occupancy, .authority, .read_authority => if (node != .interior) return error.UnsupportedInheritedAccess,
                        else => return error.UnsupportedInheritedAccess,
                    },
                    else => return error.UnsupportedInheritedAccess,
                }
                return self.at(builder, allocator, node.operands()[0].?);
            }
            const location = node;
            const kind = switch (selection) {
                .read => |property| property,
                .identity, .containing_storage => .generation,
                .write => |write| write.kind,
            };
            // A shared observation selects the same region and generation
            // as its owner but carries a different read grant. Preserve that
            // coordinate through calls without changing the owner's grants.
            const shared = location == .storage_identity and builder.effect.ports[location.storage_identity].kind == .shared;
            if (shared) {
                if (self.checked_inputs != null or self.require_storage) return error.UnsupportedInheritedAccess;
                switch (selection) {
                    .identity => return builder.intern(allocator, location),
                    .read => |property| switch (property) {
                        .reference_origin => return builder.intern(allocator, location),
                        .read_authority => return self.readPort(builder, allocator, location.storage_identity),
                        .authority => return .no,
                        else => {},
                    },
                    .write => return error.UnsupportedSharing,
                    .containing_storage => return error.UnsupportedInheritedAccess,
                }
            }
            const region = if (shared) builder.effect.ports[location.storage_identity].region else if (kind == .value_generation or kind == .value_custody) projected: {
                if (location != .storage_identity or builder.effect.ports[location.storage_identity].kind != .value_generation)
                    return error.UnsupportedProjection;
                break :projected builder.effect.ports[location.storage_identity].region;
            } else selectedStorageRegion(builder.effect.ports, coordinates, location) orelse {
                if (self.require_storage) return error.UnsupportedBody;
                return missing orelse error.UnsupportedBody;
            };
            if (self.checked_inputs) |inputs| {
                if (!coordinates.contains(.{ .region = region, .kind = .acquisition_origin }) and
                    std.mem.indexOfScalar(u32, inputs, region) == null) return error.UnsupportedStorageEstablishment;
            }
            const cell = coordinates.get(.{ .region = region, .kind = kind }) orelse return error.InvalidInterface;
            switch (selection) {
                .read => return self.readPort(builder, allocator, cell),
                .identity, .containing_storage => return builder.intern(allocator, .{ .storage_identity = cell }),
                .write => |write| {
                    const destination = write.destination;
                    if (cell == destination) return write.value;
                    // In a live stream, write the selected definitions. The
                    // ordinary write frontier already propagates them to
                    // aliases. Only a frozen call exit needs the reflection
                    // here. Saved observations never follow an alias write.
                    if (self.versions == null or !kind.followsStorageAlias()) return missing.?;
                    const overlaps = builder.known_alias.get(
                        builder.effect.ports[destination].region,
                        region,
                    );
                    if (overlaps) |same| return if (same) write.value else missing.?;
                    return try builder.intern(allocator, .{ .select = .{
                        .read = destination,
                        .write = cell,
                        .value = write.value,
                        .fallback = missing.?,
                    } });
                },
            }
        }
    };

    fn mapTerms(
        builder: *Builder,
        allocator: std.mem.Allocator,
        term: Id,
        transform: anytype,
        resolved: *std.AutoHashMapUnmanaged(Id, Id),
    ) !Id {
        const root = builder.followKnownDecision(term);
        var pending: std.ArrayList(Id) = .empty;
        defer pending.deinit(allocator);
        try pending.append(allocator, root);
        visit: while (pending.items.len != 0) {
            const id = pending.items[pending.items.len - 1];
            if (resolved.contains(id)) {
                _ = pending.pop();
                continue;
            }
            const node = builder.effect.nodes.items[@intFromEnum(id)];
            const value = if (node == .draw) mapped: {
                const d = node.draw;
                if (d.tail) return builder.distinguish(d);
                var col = d.column;
                const before = pending.items.len;
                while (col != .no) {
                    const cell = builder.effect.nodes.items[@intFromEnum(col)].column;
                    const child = builder.followKnownDecision(cell[0]);
                    if (!resolved.contains(child)) try pending.append(allocator, child);
                    col = cell[1];
                }
                if (pending.items.len != before) continue :visit;
                var values: std.ArrayList(Id) = .empty;
                defer values.deinit(allocator);
                col = d.column;
                while (col != .no) {
                    const cell = builder.effect.nodes.items[@intFromEnum(col)].column;
                    try values.append(allocator, resolved.get(builder.followKnownDecision(cell[0])).?);
                    col = cell[1];
                }
                break :mapped try Draw.project(builder, allocator, d.name, d.rank, values.items);
            } else if (transform.descend(node)) mapped: {
                var cell = node;
                for (node.operands(), 0..) |operand, index| {
                    const child = builder.followKnownDecision(operand orelse continue);
                    cell.operandPtr(@intCast(index)).* = resolved.get(child) orelse {
                        try pending.append(allocator, child);
                        continue :visit;
                    };
                }
                if (cell == .select) {
                    const choice = try builder.intern(allocator, cell);
                    break :mapped try builder.reduceDecisionRoot(allocator, choice);
                }
                break :mapped try transform.map(builder, allocator, cell);
            } else try transform.map(builder, allocator, node);
            try resolved.put(allocator, id, value);
            _ = pending.pop();
        }
        return resolved.get(root).?;
    }

    // A selection is a pair of existing DAG terms. Both are substituted
    // under the same branch predicates, including when following a dependency.
    const Observation = struct {
        origin: Id,
        snapshot: Id,

        fn component(builder: *Builder, allocator: std.mem.Allocator, coordinates: *const Coordinates, source: elementary.ObservationSource, kind: Property.Kind) !Id {
            if (source.through) |member| {
                return StorageSelection.readPath(builder, allocator, coordinates, null, .{
                    .origin = source.selection(),
                    .member = member,
                }, .{ .read = kind });
            }
            const property: Property = switch (kind) {
                .reference_origin => source.selection(),
                .generation_snapshot => source.observation,
                .backing_valid => .{ .region = source.bundle_region orelse source.region, .kind = .backing_valid },
                else => unreachable,
            };
            const port = coordinates.get(property) orelse return error.InvalidInterface;
            // A fixed address is independent of its reaching generation.
            if (kind == .reference_origin and property.kind == .generation) return builder.intern(allocator, .{ .storage_identity = port });
            return builder.read(allocator, port, builder.effect.ports);
        }

        fn load(builder: *Builder, allocator: std.mem.Allocator, coordinates: *const Coordinates, source: elementary.ObservationSource) !Observation {
            if (source.observation.kind == .generation) {
                if (source.bundle_region != null or source.observation.region != source.region) return error.InvalidProperty;
            } else if (source.observation.kind != .generation_snapshot) return error.InvalidProperty;
            var saved: Observation = .{
                .origin = try component(builder, allocator, coordinates, source, .reference_origin),
                .snapshot = try component(builder, allocator, coordinates, source, .generation_snapshot),
            };
            // A stored projection has exactly the same shape as
            // one passed to a call or returned inside a value.
            if (source.projection) |projection| {
                if (projection.member) |path| {
                    const root = saved.origin;
                    var parts: std.AutoHashMapUnmanaged(Id, Id) = .empty;
                    defer parts.deinit(allocator);
                    var member = path.*;
                    for (1..path.path.len + 1) |depth| {
                        member.path = path.path[0..depth];
                        var select: StorageSelection = .{ .member = &member, .selection = .identity, .coordinates = coordinates, .missing = null };
                        const identity = try mapTerms(builder, allocator, root, select, &parts);
                        parts.clearRetainingCapacity();
                        select.selection = .{ .read = .value_generation };
                        const version = try mapTerms(builder, allocator, root, select, &parts);
                        parts.clearRetainingCapacity();
                        saved = .{
                            .origin = try builder.intern(allocator, .{ .projected = .{ identity, saved.origin } }),
                            .snapshot = try builder.intern(allocator, .{ .projected = .{ version, saved.snapshot } }),
                        };
                    }
                } else if (projection.exact) return error.InvalidProperty;
                if (!projection.exact) saved.origin = try builder.intern(allocator, .{ .interior = saved.origin });
            }
            return saved;
        }

        // Presence is independent of temporal validity and authority. Keep
        // the decision on which a copy disappeared as an ordered obligation.
        const Presence = struct {
            fn descend(_: @This(), node: Node) bool {
                return node == .select;
            }

            fn map(_: @This(), _: *Builder, _: std.mem.Allocator, node: Node) !Id {
                return if (node == .absent_observation) .no else .yes;
            }
        };

        fn requirePresent(self: *Observation, builder: *Builder, allocator: std.mem.Allocator, diagnostic: DiagnosticId, resolved: *std.AutoHashMapUnmanaged(Id, Id)) !bool {
            const present = try mapTerms(builder, allocator, self.origin, Presence{}, resolved);
            resolved.clearRetainingCapacity();
            if (!try builder.recordCheck(allocator, .{ .operand = present, .expected = true, .origin = diagnostic })) return false;
            self.origin = builder.followKnownDecision(self.origin);
            self.snapshot = builder.followKnownDecision(self.snapshot);
            return true;
        }

        fn split(self: Observation, builder: *Builder, allocator: std.mem.Allocator, kind: std.meta.Tag(Node)) !struct { target: Observation, bound: Observation, names: ?Id } {
            const names = if (kind == .dependent) names: {
                const key = try Projection.component(builder, allocator, self.origin, kind, null);
                if (key != try Projection.component(builder, allocator, self.snapshot, kind, null)) return error.UnsupportedInheritedAccess;
                break :names key;
            } else null;
            var pair: [2]Observation = undefined;
            for (&pair, 0..) |*part, index| part.* = .{
                .origin = try Projection.component(builder, allocator, self.origin, kind, @intCast(index)),
                .snapshot = try Projection.component(builder, allocator, self.snapshot, kind, @intCast(index)),
            };
            return .{ .target = pair[0], .bound = pair[1], .names = names };
        }

        fn match(self: Observation, builder: *Builder, allocator: std.mem.Allocator, coordinates: *const Coordinates, region: u32, witness: *const elementary.Instruction.ObservationAccess.Witness) !bool {
            if (coordinates.contains(.{ .region = region, .kind = .generation })) return error.InvalidInterface;
            const saved = try Observation.load(builder, allocator, coordinates, .stored(region));
            const vacant = builder.effect.nodes.items[@intFromEnum(saved.origin)] == .absent_observation;
            if (vacant and !witness.bind_vacant)
                return builder.recordCheck(allocator, .{ .operand = .no, .expected = true, .origin = witness.diagnostic });
            // A snapshot and the current generation can be different
            // entry terms. Their equality is an obligation on the caller.
            for ([_]Property.Kind{ .reference_origin, .generation_snapshot }, [_]Id{ self.origin, self.snapshot }, [_]Id{ saved.origin, saved.snapshot }) |kind, actual, expected| {
                if (!vacant and actual != expected and !try builder.recordCheck(allocator, .{
                    .operand = expected,
                    .other = actual,
                    .expected = true,
                    .origin = witness.diagnostic,
                    .use = if (witness.bind_vacant) .match_if_present else .predicate,
                })) return false;
                if (witness.bind_vacant) {
                    const port = coordinates.get(.{ .region = region, .kind = kind }) orelse return error.InvalidInterface;
                    try builder.write(allocator, port, kind, actual);
                }
            }
            return true;
        }

        fn validate(self: Observation, builder: *Builder, allocator: std.mem.Allocator, coordinates: *const Coordinates, checked_inputs: ?[]const u32, diagnostics: elementary.Instruction.ObservationAccess.Validation) !bool {
            var resolved: std.AutoHashMapUnmanaged(Id, Id) = .empty;
            defer resolved.deinit(allocator);
            for ([_]Property.Kind{ .backing_valid, .generation }, [_]DiagnosticId{ diagnostics.backing, diagnostics.temporal }) |kind, diagnostic| {
                const temporal = kind != .backing_valid;
                const value = try mapTerms(builder, allocator, self.origin, StorageSelection{
                    .selection = .{ .read = kind },
                    .coordinates = coordinates,
                    .checked_inputs = checked_inputs,
                    .missing = if (!temporal) .no else try builder.intern(allocator, .absent_observation),
                }, &resolved);
                resolved.clearRetainingCapacity();
                if (!try builder.recordCheck(allocator, .{
                    .operand = value,
                    .other = if (temporal) self.snapshot else null,
                    .expected = true,
                    .origin = diagnostic,
                })) return false;
            }
            return true;
        }
    };

    // Consumption affects reaching copies, including those under control
    // decisions. Earlier checks retain their original terms. A separate
    // selection from the same backing has its own trusted slot premise.
    const ConsumeSelection = struct {
        names: Id,

        const Replace = struct {
            name: u32,
            original: Id,

            fn descend(_: @This(), node: Node) bool {
                return node == .select;
            }

            fn map(self: @This(), builder: *Builder, allocator: std.mem.Allocator, node: Node) !Id {
                if (node != .fresh) return error.InvalidProperty;
                return if (node.fresh == self.name) builder.intern(allocator, .absent_observation) else self.original;
            }
        };

        fn descend(_: @This(), node: Node) bool {
            return node.operands()[0] != null;
        }

        fn map(self: @This(), builder: *Builder, allocator: std.mem.Allocator, node: Node) !Id {
            // Both the referent and every lifetime bound are necessary.
            // mapTerms distributes consumption over decisions.
            for (node.operands()) |operand| {
                const child = operand orelse continue;
                if (builder.effect.nodes.items[@intFromEnum(child)] == .absent_observation) return child;
            }
            if (node == .dependent) {
                const replace = Replace{ .name = node.dependent.name, .original = try builder.intern(allocator, node) };
                const names = builder.effect.nodes.items[@intFromEnum(self.names)];
                if (names != .select) return replace.map(builder, allocator, names);
                var memo: std.AutoHashMapUnmanaged(Id, Id) = .empty;
                defer memo.deinit(allocator);
                return mapTerms(builder, allocator, self.names, replace, &memo);
            }
            return builder.intern(allocator, node);
        }
    };

    fn applyObservation(builder: *Builder, allocator: std.mem.Allocator, coordinates: *const Coordinates, access: elementary.Instruction.ObservationAccess) anyerror!bool {
        const ports = builder.effect.ports;
        var resolved: std.AutoHashMapUnmanaged(Id, Id) = .empty;
        defer resolved.deinit(allocator);
        // Only a value access needs the saved generation. An availability
        // query or a post-cleanup commit follows an already checked place.
        const position_only = access.use == .available or access.use == .commit;
        const loaded = if (position_only) null else try Observation.load(builder, allocator, coordinates, access.source);
        var location = if (loaded) |saved| saved.origin else try Observation.component(builder, allocator, coordinates, access.source, .reference_origin);
        var consumed: ?ConsumeSelection = null;
        const slot = if (access.use == .read and access.use.read.consume == .slot) access.use.read.consume.slot else null;
        if (access.witness) |witness| {
            if ((slot != null) != (witness.bound != null) or (slot == null and access.use != .observe)) return error.InvalidProperty;
        }
        if (access.use == .read and access.use.read.consume != .none) {
            if (access.use.read.write_authority == null or access.use.read.occupancy != null) return error.InvalidProperty;
            if (access.source.through != null and access.use.read.consume == .storage) return error.UnsupportedStorageEstablishment;
            if (access.checked_inputs == null and (slot != null or access.source.selection().kind != .generation)) return error.InvalidProperty;
        }
        const update_writer = access.use == .commit;
        const move = if (update_writer) access.use.commit else null;
        var prepared: ?struct { source: u32, generation: Id, token: Id } = null;
        var writer: ?struct { port: u32, snapshot: Id } = null;
        if (access.use == .available or update_writer) {
            const kind: Property.Kind = if (update_writer) .value_custody else access.use.available.kind;
            const member = if (update_writer) null else access.use.available.member;
            if ((update_writer and (access.source.through != null or access.source.originProperty() == null)) or
                !kind.isCustody()) return error.InvalidProperty;
            // An unknown selection proves neither vacancy nor responsibility.
            const value = try mapTerms(builder, allocator, location, StorageSelection{
                .member = member,
                .selection = .{ .read = kind },
                .coordinates = coordinates,
                .missing = null,
            }, &resolved);
            resolved.clearRetainingCapacity();
            if (move) |transfer| {
                if (transfer.source.kind != .value_custody and !(transfer.source.kind == .custody and Property.isLexicalRegion(transfer.source.region))) return error.InvalidProperty;
                const source = coordinates.get(transfer.source) orelse return error.InvalidInterface;
                const token = try builder.read(allocator, source, ports);
                if (!try builder.checkAvailability(allocator, value, kind, false, transfer.occupied) or
                    !try builder.checkAvailability(allocator, token, kind, true, transfer.empty_source))
                    return false;
                prepared = .{ .source = source, .token = token, .generation = try builder.fresh(allocator) };
            } else if (access.use == .available and !try builder.checkAvailability(allocator, value, kind, access.use.available.expected, access.use.available.diagnostic))
                return false;
            if (update_writer) {
                // Commit only the selected version. Re-reading the parent
                // here would revive a loan invalidated by the RHS or cleanup.
                const port = coordinates.get(.{ .region = access.source.selection().region, .kind = .generation_snapshot }) orelse return error.InvalidInterface;
                const parent = try Projection.component(builder, allocator, try builder.read(allocator, port, ports), .projected, 1);
                const generation = if (prepared) |transfer| transfer.generation else try mapTerms(builder, allocator, location, StorageSelection{
                    .selection = .{ .read = .value_generation },
                    .coordinates = coordinates,
                    .missing = null,
                }, &resolved);
                writer = .{ .port = port, .snapshot = try builder.intern(allocator, .{ .projected = .{ generation, parent } }) };
                resolved.clearRetainingCapacity();
            }
        } else if (loaded) |saved| {
            var observation = saved;
            const validation = switch (access.use) {
                .available, .commit => unreachable,
                .observe => |observe| observe,
                .read => |read| read.validation,
                .write => |write| write.validation,
            };
            if (slot) |unavailable| {
                if (!try observation.requirePresent(builder, allocator, unavailable, &resolved))
                    return false;
                // Restrictions add obligations without changing the selection.
                // A borrow never transfers custody and cannot be peeled here.
                while (Projection.shape(builder, observation.origin) == .restricted) {
                    const pair = try observation.split(builder, allocator, .restricted);
                    if (!try pair.bound.validate(builder, allocator, coordinates, null, validation)) return false;
                    observation = pair.target;
                }
                const selection = try observation.split(builder, allocator, .dependent);
                consumed = .{ .names = selection.names.? };
                if (!try selection.bound.validate(builder, allocator, coordinates, null, validation)) return false;
                if (access.witness) |witness| {
                    if (!try selection.bound.match(builder, allocator, coordinates, witness.bound.?, witness)) return false;
                }
                observation = selection.target;
                location = observation.origin;
            }
            if (!try observation.validate(builder, allocator, coordinates, access.checked_inputs, validation)) return false;
            if (access.witness) |witness| {
                if (witness.bound == null) if (builder.lifetimes) |frame| {
                    const first = coordinates.get(.{ .region = witness.target, .kind = .reference_origin }) orelse return error.InvalidInterface;
                    if (!try frame.access(builder, allocator, first)) return false;
                };
                if (!try observation.match(builder, allocator, coordinates, witness.target, witness)) return false;
            }
        }

        const commit = access.use == .write;
        if (commit and access.use.write.operands.len != 0) {
            // Keep the evaluated location while checking the RHS. These
            // operations cannot retire its backing or consume its grant.
            if (!elementary.Instruction.preservesOperands(access.use.write.operands)) return error.UnsupportedProjection;
            var rhs: elementary.Instruction.Cursor = .{ .remaining = access.use.write.operands };
            if (!try applyStream(builder, allocator, coordinates, &rhs)) return false;
        }
        const initialize = commit and access.use.write.mode != .projected;
        if (access.use == .read or access.use == .write) {
            const vacancy = commit and access.use.write.mode == .initialize;
            const requirements = [_]struct { kind: Property.Kind, diagnostic: ?DiagnosticId }{
                .{ .kind = .read_authority, .diagnostic = if (commit) access.use.write.read_authority else access.use.read.authority },
                .{ .kind = .authority, .diagnostic = if (commit) access.use.write.authority else access.use.read.write_authority },
                .{ .kind = .occupancy, .diagnostic = if (commit) switch (access.use.write.mode) {
                    .whole => null,
                    .projected, .initialize => |diagnostic| diagnostic,
                } else access.use.read.occupancy },
            };
            for (requirements) |requirement| {
                const diagnostic = requirement.diagnostic orelse continue;
                const value = try mapTerms(builder, allocator, location, StorageSelection{ .selection = .{ .read = requirement.kind }, .coordinates = coordinates, .missing = if (vacancy and requirement.kind == .occupancy) .yes else .no }, &resolved);
                resolved.clearRetainingCapacity();
                if (!try builder.recordCheck(allocator, .{ .operand = value, .expected = !(vacancy and requirement.kind == .occupancy), .origin = diagnostic }))
                    return false;
            }
        }
        if (access.use == .read and access.use.read.consume == .storage) {
            const target = try builder.effect.uniqueTarget(allocator, coordinates, builder.followKnownDecision(location), .contents) orelse return error.UnsupportedStorageEstablishment;
            if (target.kind != .generation) return error.UnsupportedStorageEstablishment;
            var retire: elementary.Instruction.Cursor = .{ .remaining = &.{.{
                .operation = .{ .retire_storage = target.region },
                .diagnostic = access.use.read.consume.storage,
            }} };
            return applyStream(builder, allocator, coordinates, &retire);
        }
        if (writer) |updated| try builder.write(allocator, updated.port, .generation_snapshot, updated.snapshot);
        if (prepared) |transfer| try builder.write(allocator, transfer.source, ports[transfer.source].kind, try builder.intern(allocator, .vacant_custody));
        if (prepared == null and consumed == null and !initialize) return true;
        for (ports, 0..) |property, index| {
            const port: u32 = @intCast(index);
            const kind = property.kind;
            if (consumed) |selection| {
                if (kind != .reference_origin and kind != .generation_snapshot) continue;
                const value = try builder.read(allocator, port, ports);
                if (builder.effect.nodes.items[@intFromEnum(value)].operands()[0] == null) continue;
                const next = try mapTerms(builder, allocator, value, selection, &resolved);
                if (next != value) try builder.write(allocator, port, kind, next);
                continue;
            }
            const replacement: Id = if (prepared) |transfer| switch (kind) {
                .value_custody => transfer.token,
                .value_generation => transfer.generation,
                else => continue,
            } else if (kind == .occupancy) .yes else continue;
            const value = try builder.read(allocator, port, ports);
            const next = try mapTerms(builder, allocator, location, StorageSelection{
                .selection = .{ .write = .{ .kind = kind, .destination = port, .value = replacement } },
                .coordinates = coordinates,
                .missing = value,
            }, &resolved);
            resolved.clearRetainingCapacity();
            if (next != value) try builder.write(allocator, port, kind, next);
        }
        return true;
    }

    pub fn thenInstructions(self: *const EffectSummary, allocator: std.mem.Allocator, operations: []const elementary.Instruction) !EffectSummary {
        if (operations.len == 0) return self.share();
        var stream: elementary.Instruction.Cursor = .{ .remaining = operations };
        return publishStream(allocator, self.ports, self, self, &stream);
    }

    pub const Closure = struct {
        effects: std.ArrayList(EffectSummary) = .empty,

        // A singleton graph can still represent several outcomes.
        fn hasAlternatives(self: *const Closure) bool {
            return switch (self.effects.items.len) {
                0 => false,
                1 => self.effects.items[0].has_draws,
                else => true,
            };
        }

        /// A call to a function with no outcomes still evaluates its
        /// arguments. Keep one terminal edge for that invocation. Ordinary
        /// unions can use the empty set to represent the same relation.
        pub fn retainInvocation(self: *Closure, allocator: std.mem.Allocator, ports: []const Property) !void {
            if (self.effects.items.len != 0) return;
            try self.effects.ensureUnusedCapacity(allocator, 1);
            self.effects.appendAssumeCapacity(try disabledEffect(allocator, ports));
        }

        pub fn then(self: *const Closure, allocator: std.mem.Allocator, suffixes: []const *const EffectSummary) !Closure {
            return self.compose(allocator, suffixes, null);
        }

        /// All alternatives of a function share one parameter mapping.
        pub fn thenBound(self: *const Closure, allocator: std.mem.Allocator, suffixes: []const *const EffectSummary, binding: []const u32) !Closure {
            return self.compose(allocator, suffixes, binding);
        }

        fn compose(self: *const Closure, allocator: std.mem.Allocator, suffixes: []const *const EffectSummary, binding: ?[]const u32) !Closure {
            if (self.effects.items.len == 0) return .{};
            const interface = &self.effects.items[0];
            for (self.effects.items[1..]) |*effect| try interface.checkInterface(effect);
            if (binding == null) for (suffixes) |suffix| try interface.checkInterface(suffix);

            var result: Closure = .{};
            errdefer result.deinit(allocator);
            var index: EffectIndex = .empty;
            defer index.deinit(allocator);
            var disabled: ?EffectSummary = null;
            defer if (disabled) |*effect| effect.deinit(allocator);
            for (self.effects.items) |*prefix| {
                if (!prefix.has_normal_exit and (binding == null or suffixes.len == 0)) {
                    try result.appendDistinct(allocator, &index, prefix.share());
                    continue;
                }
                if (suffixes.len == 0) {
                    // Without a successor, only failures in the prefix survive.
                    if (disabled == null) disabled = try disabledEffect(allocator, interface.ports);
                    try result.appendDistinct(allocator, &index, try prefix.thenCompatible(allocator, &disabled.?, null));
                    continue;
                }
                for (suffixes) |suffix| {
                    const effect = if (binding) |mapping|
                        try prefix.thenBound(allocator, suffix, mapping)
                    else positional: {
                        if (prefix.excludesSuccessor(suffix)) continue;
                        break :positional try prefix.thenCompatible(allocator, suffix, null);
                    };
                    try result.appendDistinct(allocator, &index, effect);
                }
            }
            try result.reduceAlternatives(allocator);
            return result;
        }

        /// Discard private value slots after proving the published roots
        /// are independent of their entry values.
        pub fn projectLocals(self: *const Closure, allocator: std.mem.Allocator, ports: []const Property, input_count: usize) !Closure {
            return self.projectBoundary(allocator, ports, input_count, &.{});
        }

        /// Publish the selected results and storage identities in interface
        /// order. Local construction order does not determine what escapes.
        /// A framed snapshot can affect checks inside the function while
        /// the caller keeps the observation it supplied on entry.
        pub fn projectBoundary(self: *const Closure, allocator: std.mem.Allocator, ports: []const Property, input_count: usize, framed_outputs: []const BoundaryOutput) !Closure {
            if (framed_outputs.len > input_count or input_count > ports.len) return error.InvalidInterface;
            for (framed_outputs, 0..) |framed, index| {
                if (framed == .publish) continue;
                if (ports[index].kind == .remainder) return error.InvalidInterface;
                if (framed == .private_snapshot and ports[index].kind != .generation_snapshot) return error.InvalidInterface;
            }
            return self.project(allocator, ports, input_count, framed_outputs);
        }

        /// At a published boundary an omitted input must also be unchanged.
        pub fn projectUnusedInputs(self: *const Closure, allocator: std.mem.Allocator, ports: []const Property) !Closure {
            return self.project(allocator, ports, null, &.{});
        }

        fn project(self: *const Closure, allocator: std.mem.Allocator, ports: []const Property, frame_inputs: ?usize, framed_outputs: []const BoundaryOutput) !Closure {
            var result: Closure = .{};
            errdefer result.deinit(allocator);
            if (self.effects.items.len == 0) return result;
            const source = &self.effects.items[0];
            if (ports.len > source.ports.len) return error.InvalidInterface;
            if (frame_inputs) |n| {
                if (n > ports.len) return error.InvalidInterface;
            }

            // The forward map rebases every identity in the surviving terms.
            // The inverse map gives each published root a unique producer.
            const binding = try allocator.alloc(u32, source.ports.len);
            defer allocator.free(binding);
            @memset(binding, discarded_result);
            const producers = try allocator.alloc(u32, ports.len);
            defer allocator.free(producers);
            var scratch: ?Coordinates = null;
            defer if (scratch) |*index| index.deinit(allocator);
            const coordinates = try source.portIndex(allocator, &scratch);
            for (ports, producers, 0..) |property, *producer, to| {
                const from = coordinates.get(property) orelse return error.InvalidInterface;
                if (binding[from] != discarded_result) return error.InvalidInterface;
                binding[from] = @intCast(to);
                producer.* = from;
            }
            if (frame_inputs != null) {
                // Framing policies are indexed by ordinary input, never a hidden role.
                for (producers[0..framed_outputs.len], 0..) |from, to| if (from != to) return error.InvalidInterface;
                for (source.ports, binding) |property, to| {
                    if (to == discarded_result and property.kind.followsStorageAlias() and !Property.isLexicalRegion(property.region))
                        return error.InvalidInterface;
                }
            }

            var index: EffectIndex = .empty;
            defer index.deinit(allocator);
            for (self.effects.items) |*effect| {
                if (!sameInterface(effect.ports, source.ports)) return error.InvalidInterface;
                if (frame_inputs == null and effect.has_normal_exit) {
                    for (binding, 0..) |to, from| {
                        if (to == discarded_result and !effect.framedBySelection(from, binding)) return error.ObservableInput;
                    }
                }
                var live = effect.checkLocalProjection(allocator, frame_inputs orelse source.ports.len, binding, .{ .outputs = framed_outputs, .mapped = frame_inputs != null }) catch |err| {
                    if (frame_inputs == null and (err == error.UninitializedLocalValue or err == error.UnpublishedStorageIdentity))
                        return error.ObservableInput;
                    return err;
                };
                defer live.deinit(allocator);
                try result.appendDistinct(allocator, &index, try effect.composeTerms(allocator, ports, binding, null, null, .{
                    .producers = producers,
                    .framed = framed_outputs,
                }, live, null));
            }
            try result.reduceAlternatives(allocator);
            return result;
        }

        /// With private roots gone, independent code paths may now
        /// differ only in the values returned to the next frame.
        pub fn factorResults(self: *Closure, allocator: std.mem.Allocator, outputs: usize) !void {
            if (self.effects.items.len < 2 or outputs == 0) return;
            const size = self.effects.items[0].ports.len;
            if (outputs > size) return error.InvalidInterface;
            try ValueChoice.factor(allocator, self, size - outputs, null);
        }

        /// Add the entries that any alternative reads or changes. Framed
        /// outputs only depend on their own entry, so they add no roots.
        pub fn includeObservedPorts(self: *const Closure, allocator: std.mem.Allocator, retained: *std.DynamicBitSetUnmanaged) !void {
            const Mark = struct {
                retained: *std.DynamicBitSetUnmanaged,

                fn visit(self_: @This(), port: u32, _: BoundaryDependency) !void {
                    self_.retained.set(port);
                }
            };
            for (self.effects.items) |*effect| {
                if (effect.ports.len != retained.capacity()) return error.InvalidInterface;
                var pending: std.ArrayList(Id) = .empty;
                defer pending.deinit(allocator);
                if (effect.has_normal_exit) {
                    for (effect.outputs.items, 0..) |output, index| {
                        // Unchanged ordinary input custody is framed in
                        // the caller; a receipt or partition is linear even
                        // when its property is forwarded untouched.
                        const kind = effect.ports[index].kind;
                        if (!kind.isCustody() and effect.outstandingDisposition(index) != null) retained.set(index);
                        if (effect.exitForwardsEntry(index)) continue;
                        if (effect.reflections(index)) |chain| {
                            var writes = chain;
                            while (writes.next()) |producer| retained.set(producer);
                            continue;
                        }
                        retained.set(index);
                        try pending.append(allocator, output);
                    }
                }
                var live = try effect.walkEntryDependencies(allocator, &pending, false, Mark{ .retained = retained });
                live.deinit(allocator);
            }
        }

        fn commonEntryChecks(first: *const EffectSummary, second: *const EffectSummary) usize {
            const count = @min(first.checks.items.len, second.checks.items.len);
            for (first.checks.items[0..count], second.checks.items[0..count], 0..) |left, right, index| {
                if (left.use != right.use or left.origin != right.origin or left.expected != right.expected) return index;
                if (!sameEntryTerm(first, left.operand, second, right.operand)) return index;
                if (left.other) |other| {
                    if (!sameEntryTerm(first, other, second, right.other orelse return index)) return index;
                } else if (right.other != null) return index;
            }
            return count;
        }

        fn sameEntryTerm(first: *const EffectSummary, left: Id, second: *const EffectSummary, right: Id) bool {
            const node = first.nodes.items[@intFromEnum(left)];
            return switch (node) {
                .ambient, .input, .storage_identity, .constant, .vacant_custody, .absent_observation, .absent_receipt => std.meta.eql(node, second.nodes.items[@intFromEnum(right)]),
                .lifetime_root, .interior, .dependent, .restricted, .borrowed, .projected, .suspended, .select, .product, .member, .column, .draw, .fresh, .fresh_receipt, .fresh_custody => false,
            };
        }

        fn reduceAlternatives(self: *Closure, allocator: std.mem.Allocator) !void {
            try self.discardCoveredFailures(allocator);
            try self.factorComplementaryReturns(allocator);
        }

        /// Factor complementary returns while keeping each branch's
        /// obligations ordered and conditional on its original decision.
        fn factorComplementaryReturns(self: *Closure, allocator: std.mem.Allocator) !void {
            if (self.effects.items.len < 2) return;
            var pairs: EffectIndex = .empty;
            defer pairs.deinit(allocator);
            var removed = try std.DynamicBitSetUnmanaged.initEmpty(allocator, self.effects.items.len);
            defer removed.deinit(allocator);
            while (true) {
                pairs.clearRetainingCapacity();
                removed.unsetAll();
                for (self.effects.items, 0..) |*effect, index| {
                    const guard = lastDecision(effect) orelse continue;
                    var key: EffectKey = .{ .hash = decisionHash(effect, guard) };
                    while (pairs.get(key)) |prior| : (key.collision += 1) {
                        const first = &self.effects.items[prior];
                        // The index only proposes siblings. Compare the full
                        // ordered prefix before removing either decision.
                        if (lastDecision(first) != guard or commonEntryChecks(first, effect) != guard) continue;
                        const combined = try factorPair(allocator, first, effect, guard) orelse continue;
                        first.deinit(allocator);
                        first.* = combined;
                        removed.set(index);
                        break;
                    } else try pairs.put(allocator, key, index);
                }
                if (removed.count() == 0) return;
                // Each merge removes a return. Its parent decision can
                // participate in the next round regardless of input order.
                self.removeMarked(allocator, removed);
            }
        }

        fn lastDecision(effect: *const EffectSummary) ?usize {
            if (!effect.has_normal_exit) return null;
            // Do not nest a private sum under an entry predicate.
            if (effect.has_draws) return null;
            var end = effect.checks.items.len;
            while (end != 0) {
                end -= 1;
                const check = effect.checks.items[end];
                if (check.origin != null) continue;
                if (check.other != null) return null;
                const term = effect.nodes.items[@intFromEnum(check.operand)];
                if (term != .input or !effect.ports[term.input].kind.isControl()) return null;
                return end;
            }
            return null;
        }

        fn decisionHash(effect: *const EffectSummary, guard: usize) u64 {
            var hash = std.hash.Wyhash.init(0);
            for (effect.checks.items[0..guard]) |check| {
                std.hash.autoHash(&hash, check.origin);
                std.hash.autoHash(&hash, check.expected);
                std.hash.autoHash(&hash, effect.nodes.items[@intFromEnum(check.operand)]);
                if (check.other) |other| std.hash.autoHash(&hash, effect.nodes.items[@intFromEnum(other)]);
            }
            std.hash.autoHash(&hash, effect.nodes.items[@intFromEnum(effect.checks.items[guard].operand)].input);
            return hash.final();
        }

        fn choose(builder: *Builder, allocator: std.mem.Allocator, control: u32, yes: Id, no: Id) !Id {
            if (yes == no) return yes;
            return builder.intern(allocator, .{ .select = .{
                .control = true,
                .read = control,
                .write = control,
                .value = yes,
                .fallback = no,
            } });
        }

        fn factorPair(allocator: std.mem.Allocator, first: *const EffectSummary, second: *const EffectSummary, common: usize) !?EffectSummary {
            const a = first.checks.items[common];
            const b = second.checks.items[common];
            const left = first.nodes.items[@intFromEnum(a.operand)];
            const right = second.nodes.items[@intFromEnum(b.operand)];
            if (a.expected == b.expected or left.input != right.input) return null;

            // A conditional change to an open tail is a guarded exit.
            // Keep the entire transfer on its arm until the caller binds it.
            for (first.ports, 0..) |port, i| {
                if (port.kind == .remainder and !sameEntryTerm(first, first.outputs.items[i], second, second.outputs.items[i])) return null;
            }
            const yes_effect = if (a.expected) first else second;
            const no_effect = if (a.expected) second else first;
            // Keep the order and provenance of each obligation. If both
            // arms test the same predicate, select its operand just like an
            // output. This also handles non-vacancy without inventing a
            // live token to make the inactive arm pass.
            var split = common + 1;
            while (split < @min(first.checks.items.len, second.checks.items.len)) : (split += 1) {
                const lhs = yes_effect.checks.items[split];
                const rhs = no_effect.checks.items[split];
                if (lhs.origin != rhs.origin or lhs.expected != rhs.expected or lhs.use != rhs.use) break;
                if (lhs.other) |other| {
                    if (!sameEntryTerm(yes_effect, other, no_effect, rhs.other orelse break)) break;
                } else if (rhs.other != null) break;
            }
            for ([_]*const EffectSummary{ first, second }) |effect| {
                for (effect.checks.items[split..]) |check|
                    if (check.use != .predicate or (check.other != null and !check.expected)) return null;
            }

            var builder = try Builder.init(allocator, first.ports, first);
            errdefer builder.effect.deinit(allocator);
            defer builder.deinitScratch(allocator);
            var yes = try builder.copyTerms(allocator, yes_effect, null, null, null, null);
            defer yes.deinit(allocator);
            _ = try yes.reduce(&builder, allocator);
            var no = try builder.copyTerms(allocator, no_effect, null, null, null, null);
            defer no.deinit(allocator);
            _ = try no.reduce(&builder, allocator);
            for (yes_effect.checks.items[0..common]) |check| {
                var prefix = check;
                prefix.operand = yes.root(check.operand);
                if (check.other) |other| prefix.other = yes.root(other);
                try builder.appendCheck(allocator, prefix);
            }
            for (yes_effect.checks.items[common + 1 .. split], no_effect.checks.items[common + 1 .. split]) |lhs, rhs| {
                var joint = lhs;
                joint.operand = try choose(&builder, allocator, left.input, yes.root(lhs.operand), no.root(rhs.operand));
                if (lhs.other) |other| joint.other = yes.root(other);
                try builder.appendCheck(allocator, joint);
            }
            for ([_]*Builder.TermCopy{ &yes, &no }, [_]*const EffectSummary{ yes_effect, no_effect }, [_]bool{ true, false }) |branch, effect, value| {
                for (effect.checks.items[split..]) |check| {
                    var guarded = check;
                    const operand = branch.root(check.operand);
                    if (check.other) |other| guarded.other = branch.root(other);
                    const bypass = guarded.other orelse if (check.expected) Id.yes else Id.no;
                    guarded.operand = try choose(&builder, allocator, left.input, if (value) operand else bypass, if (value) bypass else operand);
                    try builder.appendCheck(allocator, guarded);
                }
            }
            for (yes_effect.outputs.items, no_effect.outputs.items, first.ports, 0..) |on_true, on_false, property, ordinal| {
                // Guarded checks can reduce an unchanged input to a different
                // representative on each arm. Keep its entry identity across the join.
                const value = if (property.kind == .control or (yes_effect.exitPreservesEntry(ordinal) and no_effect.exitPreservesEntry(ordinal)))
                    try builder.intern(allocator, .{ .input = @intCast(ordinal) })
                else
                    try choose(&builder, allocator, left.input, yes.root(on_true), no.root(on_false));
                try builder.appendOutput(allocator, value);
            }
            return try builder.seal(allocator);
        }

        // A terminal path contributes only its reachable failures. A
        // surviving return that executes the same ordered check prefix
        // already publishes every one of those failures.
        fn discardCoveredFailures(self: *Closure, allocator: std.mem.Allocator) !void {
            var terminals: EffectIndex = .empty;
            defer terminals.deinit(allocator);
            var hashes: std.ArrayList(u64) = .empty;
            defer hashes.deinit(allocator);
            for (self.effects.items, 0..) |*effect, index| {
                if (effect.has_normal_exit) continue;
                try effect.hashNodes(allocator, &hashes);
                var hash = std.hash.Wyhash.init(0);
                for (effect.checks.items) |check| hashCheck(&hash, check, hashes.items);
                var key: EffectKey = .{ .hash = hash.final() };
                while (terminals.contains(key)) : (key.collision += 1) {}
                try terminals.put(allocator, key, index);
            }
            if (terminals.count() == 0) return;
            var removed = try std.DynamicBitSetUnmanaged.initEmpty(allocator, self.effects.items.len);
            defer removed.deinit(allocator);
            for (self.effects.items) |*effect| {
                if (!effect.has_normal_exit or effect.checks.items.len == 0) continue;
                try effect.hashNodes(allocator, &hashes);
                var hash = std.hash.Wyhash.init(0);
                for (effect.checks.items, 1..) |check, count| {
                    hashCheck(&hash, check, hashes.items);
                    var snapshot = hash;
                    var key: EffectKey = .{ .hash = snapshot.final() };
                    while (terminals.get(key)) |index| : (key.collision += 1) {
                        if (removed.isSet(index)) continue;
                        const terminal = &self.effects.items[index];
                        if (try effect.sameCheckPrefix(allocator, count, terminal, terminal.checks.items.len))
                            removed.set(index);
                    }
                }
            }
            self.removeMarked(allocator, removed);
        }

        fn removeMarked(self: *Closure, allocator: std.mem.Allocator, removed: std.DynamicBitSetUnmanaged) void {
            var kept: usize = 0;
            for (self.effects.items, 0..) |*effect, index| {
                if (removed.isSet(index)) {
                    effect.deinit(allocator);
                } else {
                    self.effects.items[kept] = effect.*;
                    kept += 1;
                }
            }
            self.effects.shrinkRetainingCapacity(kept);
        }

        /// Return the insertion key only when the union does not cover the
        /// candidate. Hashes locate witnesses; root comparison proves inclusion.
        fn uncoveredKey(self: *const Closure, allocator: std.mem.Allocator, index: *const EffectIndex, effect: *const EffectSummary) !?EffectKey {
            if (effect.alwaysDisabled()) return null;
            var key: EffectKey = .{ .hash = try effect.rootHash() };
            while (index.get(key)) |candidate| : (key.collision += 1) {
                if (try self.effects.items[candidate].sameEffect(allocator, effect)) return null;
            }
            // A disabled continuation can still report earlier violations.
            // A returning path with the same ordered prefix already covers
            // all of them, including after publication drops that terminal.
            if (!effect.has_normal_exit) {
                const count = effect.checks.items.len;
                for (self.effects.items) |*candidate| {
                    if (!candidate.has_normal_exit or candidate.checks.items.len < count) continue;
                    if (try candidate.sameCheckPrefix(allocator, count, effect, count)) return null;
                }
                return key;
            }
            // A trailing silent guard can only remove normal transitions.
            // Compare all surviving roots together so the proof also preserves
            // fresh-name correlations between earlier checks and outputs.
            if (effect.has_normal_exit) {
                var prefix = effect.*;
                prefix.owner = null;
                while (prefix.checks.items.len != 0 and prefix.checks.getLast().origin == null and prefix.checks.getLast().use == .predicate) {
                    prefix.checks.items.len -= 1;
                    var covering: EffectKey = .{ .hash = try prefix.hashRoots(allocator) };
                    while (index.get(covering)) |candidate| : (covering.collision += 1) {
                        if (try self.effects.items[candidate].sameEffect(allocator, &prefix)) return null;
                    }
                }
            }
            return key;
        }

        fn appendDistinct(self: *Closure, allocator: std.mem.Allocator, index: *EffectIndex, effect: EffectSummary) !void {
            var owned = effect;
            defer owned.deinit(allocator);
            const key = try self.uncoveredKey(allocator, index, &owned) orelse return;
            try self.effects.ensureUnusedCapacity(allocator, 1);
            try index.put(allocator, key, self.effects.items.len);
            self.effects.appendAssumeCapacity(owned.share());
        }

        pub fn deinit(self: *Closure, allocator: std.mem.Allocator) void {
            for (self.effects.items) |*effect| effect.deinit(allocator);
            self.effects.deinit(allocator);
        }
    };

    /// A substitution decides which roots survive. Every dropped obligation
    /// must have been discharged, unless its entry remains with the caller.
    fn checkLocalProjection(self: *const EffectSummary, allocator: std.mem.Allocator, input_count: usize, binding: []const u32, frame: struct {
        mapped: bool = false,
        outputs: []const BoundaryOutput = &.{},
        origins: []const ?Selection = &.{},
        supplied: bool = false,
    }) !std.DynamicBitSetUnmanaged {
        var pending: std.ArrayList(Id) = .empty;
        defer pending.deinit(allocator);
        if (self.has_normal_exit) {
            for (self.ports, binding, self.outputs.items, 0..) |property, to, output, port| {
                // Preserve the exact input tail unless this path requires
                // that very input to be empty. A private reset cannot serve
                // as evidence and a different tail is never interchangeable.
                // Hidden inputs may be discovered after allocating private slots.
                // Validate the old tail by its source coordinate, before rebasing.
                const input = (if (frame.mapped) to else port) < input_count;
                if (input and property.kind == .remainder) {
                    const tail = (try self.populationExtent(output)).entry;
                    if (tail != port) {
                        if (tail != null or !self.requiresEmpty(port)) return error.OutstandingCustody;
                    }
                }
                if (to == discarded_result) {
                    if (input and (property.kind.isCustody() or property.kind.isGrant()) and self.framedBySelection(port, binding)) continue;
                    if (self.outstandingDisposition(port)) |err| return err;
                    if (property.kind.isGrant() and try self.selectsGrant(allocator, output, null)) return error.OutstandingExecution;
                } else if (!absentBinding(to)) {
                    if (port < frame.outputs.len and frame.outputs[port] != .publish) continue;
                    if (port < frame.origins.len and frame.origins[port] != null and self.exitPreservesEntry(port)) continue;
                    try pending.append(allocator, output);
                }
            }
        }
        const Validate = struct {
            input_count: usize,
            mapped: bool,
            binding: []const u32,

            fn visit(projection: @This(), port: u32, dependency: BoundaryDependency) !void {
                // Storage can be established inside the function. Its name
                // can escape without reading a prior value at that position.
                const omitted = projection.binding[port] == discarded_result;
                switch (dependency) {
                    .storage_identity => if (omitted) return error.UnpublishedStorageIdentity,
                    .entry_value => if (omitted or (if (projection.mapped) projection.binding[port] else port) >= projection.input_count) return error.UninitializedLocalValue,
                }
            }
        };
        return self.walkEntryDependencies(allocator, &pending, frame.supplied, Validate{ .input_count = input_count, .binding = binding, .mapped = frame.mapped });
    }

    const BoundaryDependency = enum { entry_value, storage_identity };

    fn walkEntryDependencies(self: *const EffectSummary, allocator: std.mem.Allocator, pending: *std.ArrayList(Id), supplied: bool, visitor: anytype) !std.DynamicBitSetUnmanaged {
        for (self.checks.items) |check| {
            // The continuation need not substitute a product a second
            // time. Keep every producer also used by a check or an exit.
            if (supplied and check.use == .supply) continue;
            try pending.append(allocator, check.operand);
            if (check.other) |other| try pending.append(allocator, other);
        }
        return self.walkDependencies(allocator, pending, visitor);
    }

    /// A widened coordinate may satisfy access obligations, but must not
    /// escape in a result or decide whether a path (even a failure) runs.
    pub fn exportsAnyInput(self: *const EffectSummary, allocator: std.mem.Allocator, inputs: *const std.DynamicBitSetUnmanaged) !bool {
        const Probe = struct {
            inputs: *const std.DynamicBitSetUnmanaged,
            found: bool = false,

            fn visit(probe: *@This(), port: u32, _: BoundaryDependency) !void {
                if (port < probe.inputs.capacity() and probe.inputs.isSet(port)) probe.found = true;
            }
        };
        var pending: std.ArrayList(Id) = .empty;
        defer pending.deinit(allocator);
        for (self.checks.items) |check| {
            if (check.origin != null) continue;
            try pending.append(allocator, check.operand);
            if (check.other) |other| try pending.append(allocator, other);
        }
        if (self.has_normal_exit) try pending.appendSlice(allocator, self.outputs.items[inputs.capacity()..]);
        if (pending.items.len == 0) return false;
        var probe = Probe{ .inputs = inputs };
        var seen = try self.walkDependencies(allocator, &pending, &probe);
        defer seen.deinit(allocator);
        return probe.found;
    }

    fn walkDependencies(self: *const EffectSummary, allocator: std.mem.Allocator, pending: *std.ArrayList(Id), visitor: anytype) !std.DynamicBitSetUnmanaged {
        var seen = try std.DynamicBitSetUnmanaged.initEmpty(allocator, self.nodes.items.len);
        errdefer seen.deinit(allocator);
        while (pending.pop()) |id| {
            const index = @intFromEnum(id);
            if (seen.isSet(index)) continue;
            seen.set(index);
            const node = self.nodes.items[index];
            for (node.operands()) |maybe_producer| {
                if (maybe_producer) |producer| try pending.append(allocator, producer);
            }
            switch (node) {
                .product, .member, .column, .draw => {},
                .input => |port| try visitor.visit(port, .entry_value),
                .storage_identity => |port| try visitor.visit(port, .storage_identity),
                .select => |select| {
                    const dependency: BoundaryDependency = if (select.control) .entry_value else .storage_identity;
                    try visitor.visit(select.read, dependency);
                    try visitor.visit(select.write, dependency);
                },
                .ambient, .lifetime_root, .interior, .dependent, .restricted, .borrowed, .projected, .suspended, .constant, .fresh, .fresh_receipt, .fresh_custody, .vacant_custody, .absent_observation, .absent_receipt => {},
            }
        }
        return seen;
    }

    fn hashNode(node: Node, hashes: []const u64, ports: []const Property) u64 {
        const tag = std.meta.activeTag(node);
        var hash = std.hash.Wyhash.init(0);
        std.hash.autoHash(&hash, tag);
        // Accumulate occurrence fingerprints over the tail, including
        // multiplicity. A hit is only a candidate for exact root matching.
        if (node == .member) {
            std.hash.autoHash(&hash, hashes[@intFromEnum(node.member[0])]);
            return hash.final() +% hashes[@intFromEnum(node.member[1])];
        }
        if (node == .product) std.hash.autoHash(&hash, node.product.kind);
        if (node == .borrowed) std.hash.autoHash(&hash, node.borrowed.writable);
        if (node == .suspended) {
            std.hash.autoHash(&hash, node.suspended.until);
            std.hash.autoHash(&hash, node.suspended.lifetime_only);
        }
        switch (node) {
            .draw => |d| {
                std.hash.autoHash(&hash, d.rank);
                std.hash.autoHash(&hash, d.tail);
                std.hash.autoHash(&hash, hashes[@intFromEnum(d.column)]);
            },
            .member => unreachable,
            .constant => |value| std.hash.autoHash(&hash, value),
            .ambient => |permission| std.hash.autoHash(&hash, permission),
            .lifetime_root, .interior => |base| std.hash.autoHash(&hash, hashes[@intFromEnum(base)]),
            .input, .storage_identity => |port| std.hash.autoHash(&hash, port),
            // The exact comparison checks the identity relation.
            .fresh_receipt => |receipt| std.hash.autoHash(&hash, receipt.worker),
            .fresh, .fresh_custody, .vacant_custody, .absent_observation, .absent_receipt => {},
            .column, .product, .dependent, .restricted, .borrowed, .projected, .suspended => for (node.operands()) |term| std.hash.autoHash(&hash, hashes[@intFromEnum(term.?)]),
            .select => |select| {
                std.hash.autoHash(&hash, predicateKey(ports, select));
                std.hash.autoHash(&hash, hashes[@intFromEnum(select.value)]);
                std.hash.autoHash(&hash, hashes[@intFromEnum(select.fallback)]);
            },
        }
        return hash.final();
    }

    fn hashNodes(self: *const EffectSummary, allocator: std.mem.Allocator, hashes: *std.ArrayList(u64)) !void {
        try hashes.resize(allocator, self.nodes.items.len);
        for (self.nodes.items, 0..) |node, index|
            hashes.items[index] = hashNode(node, hashes.items[0..index], self.ports);
    }

    fn hashCheck(hash: *std.hash.Wyhash, check: Check, hashes: []const u64) void {
        std.hash.autoHash(hash, check.use);
        std.hash.autoHash(hash, check.expected);
        std.hash.autoHash(hash, check.origin);
        std.hash.autoHash(hash, hashes[@intFromEnum(check.operand)]);
        const other_hash: ?u64 = if (check.other) |other| hashes[@intFromEnum(other)] else null;
        std.hash.autoHash(hash, other_hash);
    }

    // Numbering and physical sharing do not contribute to this hash.
    // The closure has one fixed interface, validated by composition.
    fn rootHash(self: *const EffectSummary) !u64 {
        const owner = self.owner.?;
        if (owner.hash) |cached| return cached;
        const result = try self.hashRoots(owner.lifetime.allocator);
        owner.hash = result;
        return result;
    }

    fn hashRoots(self: *const EffectSummary, allocator: std.mem.Allocator) !u64 {
        return self.hashBoundary(allocator, self.outputs.items.len);
    }

    fn hashBoundary(self: *const EffectSummary, allocator: std.mem.Allocator, visible: usize) !u64 {
        var inline_hashes: [64]u64 = undefined;
        const count = self.nodes.items.len;
        const hashes = if (count <= inline_hashes.len) inline_hashes[0..count] else try allocator.alloc(u64, count);
        defer if (count > inline_hashes.len) allocator.free(hashes);
        for (self.nodes.items, 0..) |node, index|
            hashes[index] = hashNode(node, hashes[0..index], self.ports);
        var hash = std.hash.Wyhash.init(0);
        std.hash.autoHash(&hash, self.checks.items.len);
        for (self.checks.items) |check| hashCheck(&hash, check, hashes);
        std.hash.autoHash(&hash, self.has_normal_exit);
        std.hash.autoHash(&hash, self.outputs.items.len);
        for (self.outputs.items, 0..) |output, i| {
            // Pair paths that already share the same private choices.
            if (i >= visible and ValueChoice.candidate(self.ports[i], self.nodes.items[@intFromEnum(output)])) continue;
            std.hash.autoHash(&hash, hashes[@intFromEnum(output)]);
        }
        return hash.final();
    }

    // Frame a port only if no arm mentions it and no write can
    // change it through aliasing. Coordinates retain interface order.
    fn projectLoopPorts(allocator: std.mem.Allocator, ports: []const Property, blocks: []const *const InstructionList) ![]Property {
        var mentioned: std.AutoHashMapUnmanaged(Property, void) = .empty;
        defer mentioned.deinit(allocator);
        const Kind = @FieldType(Property, "kind");
        var written: std.EnumSet(Kind) = .initEmpty();
        for (blocks) |block| for (block.operations.items) |instruction| {
            const operation = instruction.operation.property;
            try mentioned.put(allocator, operation.target, {});
            try mentioned.put(allocator, operation.operand(), {});
            if (operation.other) |other| try mentioned.put(allocator, other, {});
            switch (operation.action) {
                .require, .authorize, .require_identity, .require_location, .require_available => {},
                else => written.insert(operation.target.kind),
            }
        };
        var result: std.ArrayList(Property) = .empty;
        defer result.deinit(allocator);
        for (ports) |port| {
            if (written.contains(port.kind) or mentioned.contains(port))
                try result.append(allocator, port);
        }
        return try result.toOwnedSlice(allocator);
    }

    fn closeBlocks(allocator: std.mem.Allocator, ports: []const Property, blocks: []const *const InstructionList) !Closure {
        const projected = try projectLoopPorts(allocator, ports, blocks);
        defer allocator.free(projected);
        const arms = try allocator.alloc(EffectSummary, blocks.len);
        defer allocator.free(arms);
        var initialized: usize = 0;
        defer for (arms[0..initialized]) |*arm| arm.deinit(allocator);
        const references = try allocator.alloc(*const EffectSummary, blocks.len);
        defer allocator.free(references);
        for (blocks, arms, references) |block, *arm, *reference| {
            arm.* = try publish(allocator, block, projected);
            initialized += 1;
            reference.* = arm;
        }
        return closeIterations(allocator, projected, references);
    }

    /// Repeating a deterministic body has no normal exit. Detect a periodic
    /// power with a moving checkpoint, so discarded powers release their DAGs.
    pub fn repeatForever(self: *const EffectSummary, allocator: std.mem.Allocator) !EffectSummary {
        var current = self.share();
        defer current.deinit(allocator);
        var checkpoint = current.share();
        defer checkpoint.deinit(allocator);
        var interval: usize = 1;
        var remaining = interval;
        while (current.has_normal_exit) {
            const next = try current.thenCompatible(allocator, self, null);
            current.deinit(allocator);
            current = next;
            if (try checkpoint.sameEffect(allocator, &current)) {
                var stop = try disabledEffect(allocator, self.ports);
                defer stop.deinit(allocator);
                return current.thenCompatible(allocator, &stop, null);
            }
            remaining -= 1;
            if (remaining == 0) {
                checkpoint.deinit(allocator);
                checkpoint = current.share();
                interval = interval *| 2;
                remaining = interval;
            }
        }
        return current.share();
    }

    /// Backedges include the condition that admits the iteration. Exits
    /// start at the header and can describe condition-false or break paths.
    /// Failures reached on a backedge survive even if no exit is enabled.
    pub fn closeLoop(allocator: std.mem.Allocator, ports: []const Property, backedges: []const *const EffectSummary, exits: []const *const EffectSummary) !Closure {
        const edges = try allocator.alloc(FlowEdge, try std.math.add(usize, backedges.len, exits.len));
        defer allocator.free(edges);
        for (edges[0..backedges.len], backedges) |*edge, effect|
            edge.* = .{ .target = 0, .effect = effect };
        for (edges[backedges.len..], exits) |*edge, effect|
            edge.* = .{ .target = 1, .effect = effect };
        return closeFlow(allocator, ports, &.{ edges, &.{} }, 0, 1);
    }

    pub const CallTransition = struct {
        frame: ?*const @import("call_frame.zig").CallFrame = null,
        worker: ?FunctionId = null,
        staging: ?u32 = null,
        population_names: ?InvocationNames = null,
        coordinates: []const u32,
        origins: []const ?Selection,
        input_count: usize,
        arguments: []const elementary.Instruction = &.{},
        continuation: []const elementary.Instruction = &.{},
        result_vacancy: ?DiagnosticId = null,

        fn retired(allocator: std.mem.Allocator, effect: *const EffectSummary, coordinates: *const Coordinates, region: u32) !bool {
            for ([_]Property.Kind{ .occupancy, .backing_valid, .custody }) |kind| {
                const port = coordinates.get(.{ .region = region, .kind = kind }) orelse return error.InvalidInterface;
                if (kind == .custody) return effect.exitProvesVacantCustody(allocator, port, null);
                if (!effect.exitIsBooleanConstant(port, false)) return false;
            }
            unreachable;
        }

        fn apply(call: CallTransition, allocator: std.mem.Allocator, incoming: *const EffectSummary, callee: *const EffectSummary) !EffectSummary {
            var builder = try Builder.open(allocator, incoming);
            defer builder.deinit(allocator);
            try call.extend(allocator, &builder, callee, &.{});
            return builder.freeze(allocator);
        }

        fn extend(call: CallTransition, allocator: std.mem.Allocator, builder: *Builder, callee: *const EffectSummary, openings: []const Opening) !void {
            if (call.input_count > callee.ports.len or (call.origins.len != 0 and call.origins.len != call.input_count) or call.coordinates.len != callee.ports.len)
                return error.InvalidInterface;
            try builder.instructionsFrom(allocator, call.arguments);
            try builder.flush(allocator);
            if (!builder.effect.has_normal_exit) return;
            const prefix = &builder.effect;
            const mapping = try allocator.dupe(u32, call.coordinates);
            defer allocator.free(mapping);
            const symbolic = try allocator.dupe(?Selection, call.origins);
            defer allocator.free(symbolic);
            const Query = struct { origin: Property, role: TargetRole };
            var regions: std.AutoHashMapUnmanaged(Query, ?Target) = .empty;
            defer regions.deinit(allocator);
            var has_symbolic = false;
            for (symbolic, mapping[0..symbolic.len], callee.ports[0..symbolic.len], 0..) |*source, *slot, formal, ordinal| {
                const selection = if (source.*) |*selected| selected else continue;
                // Resolve the slot before considering its target. A slot can
                // be exact even when the observation it holds is conditional.
                var concrete_target: ?Target = null;
                while (true) {
                    // A stored reference must be loaded from its own slot
                    // before asking which grant protects the final target.
                    const role: TargetRole = if (formal.kind.isGrant() and selection.through == null and selection.member == null) .grant else .contents;
                    const region = try regions.getOrPut(allocator, .{ .origin = selection.origin, .role = role });
                    if (!region.found_existing)
                        region.value_ptr.* = if (selection.origin.kind == .generation)
                            .{ .region = selection.origin.region, .bounded = false }
                        else
                            try prefix.selectedStorage(allocator, selection.origin, role);
                    const concrete = region.value_ptr.* orelse break;
                    // The last step projects either the observation slot
                    // or its referent. Both require the same shape proof.
                    const load = selection.nextLoadAt(concrete.position());
                    if (selection.receiver_capture) |graph| {
                        const member = load orelse selection.member;
                        if (member != null and (member.?.capture != null or load == null or selection.member == null) and
                            member.?.plainReceiver(graph, concrete.position()))
                        {
                            slot.* = absent_role;
                            source.* = null;
                            break;
                        }
                    }
                    if (load) |member| {
                        selection.origin = member.resolve(concrete.position(), .reference_origin) orelse return error.UnsupportedProjection;
                    } else {
                        concrete_target = concrete;
                        break;
                    }
                }
                if (source.* == null) continue;
                if (concrete_target) |concrete| {
                    const property = if (selection.member) |member|
                        member.resolve(concrete.position(), formal.kind) orelse return error.UnsupportedProjection
                    else
                        concrete.component(formal.kind) orelse {
                            slot.* = symbolic_storage;
                            has_symbolic = true;
                            continue;
                        };
                    // A fixed place may be the first access on this path.
                    // It need not have loaded an observation to build the index.
                    const target = (try prefix.portIndex(allocator, &builder.scratch_index)).get(property);
                    if (formal.kind == .reference_origin and property.kind == .generation) {
                        slot.* = symbolic_storage;
                        has_symbolic = true;
                    } else if ((concrete.bounded or concrete.kind == .value_generation) and selection.member == null) {
                        slot.* = target orelse symbolic_storage;
                        has_symbolic = true;
                    } else {
                        slot.* = target orelse return error.UnsupportedBody;
                        source.* = null;
                    }
                } else {
                    // Stored inactive payloads bind exactly as literal ones.
                    // An unresolved or conditional origin is not absence.
                    const coordinate = prefix.interface_owner.?.coordinates.?.get(selection.origin) orelse return error.InvalidInterface;
                    const term = prefix.nodes.items[@intFromEnum(prefix.outputs.items[coordinate])];
                    // A change of physical state (in particular a suspended
                    // grant) needs a distinct destination. Pure observations
                    // of a selected member remain pointwise queries.
                    if (term == .draw and callee.has_normal_exit and !callee.exitPreservesEntry(ordinal) and
                        !callee.reflectsWrites(ordinal) and !callee.acceptsSelectedExit(ordinal, callee.outputs.items[ordinal], callee.nodes.items))
                        return builder.distinguish(term.draw);
                    if (term == .absent_observation) {
                        if (selection.receiver_capture != null) return error.UnsupportedProjection;
                        slot.* = absent_input;
                        source.* = null;
                    } else {
                        slot.* = symbolic_storage;
                        has_symbolic = true;
                    }
                }
            }
            if (builder.lifetimes) |life| if (life.ranges.len > 1) {
                for (callee.ports[0..call.input_count], mapping[0..call.input_count]) |port, mapped| {
                    if (port.kind != .remainder) continue;
                    for (life.ranges) |range| {
                        if (range.active != mapped + 1) continue;
                        if (!try life.access(builder, allocator, range.first)) return builder.stop();
                        break;
                    } else return error.InvalidInterface;
                }
            };
            if (has_symbolic and callee.has_normal_exit)
                try callee.validateSelections(symbolic, mapping[0..call.input_count], call.frame != null);
            // A replacement may still read the previous result at this site.
            // Keep both identities distinct until the call retires one.
            var displaced: ?u32 = null;
            for (callee.ports[call.input_count..], mapping[call.input_count..]) |result, actual| {
                if (result.kind != .acquisition_origin or actual >= prefix.ports.len) continue;
                const preferred = prefix.ports[actual].region;
                if (!Property.isLexicalRegion(preferred)) continue;
                for (mapping[0..call.input_count]) |index| {
                    if (index < prefix.ports.len and prefix.ports[index].region == preferred) break;
                } else continue;
                const owner = prefix.interface_owner orelse return error.InvalidInterface;
                if (owner.coordinates == null) owner.coordinates = try indexPorts(owner.lifetime.allocator, prefix.ports);
                const coordinates = &owner.coordinates.?;
                const temporary = call.staging orelse return error.UnsupportedStorageEstablishment;
                if (displaced != null) return error.UnsupportedStorageEstablishment;
                for (mapping) |index| {
                    if (index < prefix.ports.len and prefix.ports[index].region == temporary) return error.UnsupportedStorageEstablishment;
                }
                displaced = preferred;
                for (callee.ports[call.input_count..], mapping[call.input_count..]) |output, *slot| {
                    if (output.region == result.region)
                        slot.* = coordinates.get(.{ .region = temporary, .kind = output.kind }) orelse return error.InvalidInterface;
                }
            }
            var binding: CallBinding = .{
                .input_count = call.input_count,
                .diagnostic = call.result_vacancy,
                .openings = openings,
                .population_names = call.population_names,
                .domain_frame = builder.lifetimes != null,
                .origins = if (has_symbolic) symbolic else &.{},
                .worker = call.worker,
            };
            var plan = try callee.planBinding(allocator, prefix.ports, mapping, prefix, binding);
            defer plan.deinit(allocator);
            binding.shared = plan.shared.items;
            const entry_checks = prefix.checks.items.len;
            const changed = !plan.unchanged and !(plan.positional and callee.identity);
            if (changed) {
                try callee.extendTerms(allocator, builder, if (plan.positional) null else mapping, null, null, plan.live, if (plan.positional) null else binding);
            }
            const bound = &builder.effect;
            if (!bound.has_normal_exit) return;
            // Both views refer to the same DAG. Take the view after grafting
            // so that no node slice can dangle when the arrays grow.
            if (call.frame) |frame| {
                var before = bound.*;
                before.checks.items = before.checks.items[0..entry_checks];
                if (changed) before.outputs = builder.previous;
                var decisions: BoundView.Decisions = .{ .normal = bound };
                defer decisions.deinit(allocator);
                try frame.checkReturn(allocator, .{
                    .effect = callee,
                    .ports = before.ports,
                    .caller = &before,
                    .binding = mapping[0..call.input_count],
                    .origins = call.origins,
                    .decisions = &decisions,
                    .demand = builder.demand,
                });
            }
            if (displaced) |previous| {
                const temporary = call.staging.?;
                const coordinates = &bound.interface_owner.?.coordinates.?;
                if (!try retired(allocator, bound, coordinates, temporary)) {
                    if (!try retired(allocator, bound, coordinates, previous)) return error.UnsupportedStorageEstablishment;
                    // The exchange renames places in the DAG. The lifetime
                    // frame belongs to the whole edge, including its continuation.
                    const lifetimes = builder.lifetimes;
                    const demand = builder.demand;
                    const base = builder.draw_base;
                    var frozen = try builder.freeze(allocator);
                    defer frozen.deinit(allocator);
                    var renamed = try frozen.projectFrame(allocator, coordinates, &.{.{ .a = previous, .b = temporary }}, null);
                    defer renamed.deinit(allocator);
                    builder.* = try Builder.open(allocator, &renamed);
                    builder.lifetimes = lifetimes;
                    builder.demand = demand;
                    builder.draw_base = base;
                }
            }
            try builder.instructionsFrom(allocator, call.continuation);
        }
    };

    fn hasNoStorageIdentity(effect: *const EffectSummary, region: u32) bool {
        for (effect.nodes.items) |node| {
            if (node == .storage_identity and effect.ports[node.storage_identity].region == region) return false;
        }
        return true;
    }

    pub const PopulationHeader = struct {
        // Endpoint and bound observations travel with the retained version.
        const endpoints = 4;
        pub const witnesses = 2 + endpoints;
        pub const width = witnesses + 2;
    };

    /// Retained observations are ordinary graph roots. The closed interval
    /// starts with the domain witness and ends with the retention predicate.
    /// An open frame also owes the caller an arbitrary, unenumerated remainder.
    pub const LifetimeRange = struct {
        selector: ?Property = null,
        first: u32,
        active: u32,
        open: bool,
    };

    const LifetimeFrame = struct {
        ranges: []const LifetimeRange,
        diagnostic: DiagnosticId,

        // While a role holds a new obligation, a different role cannot
        // independently act on that same population. Keep the condition
        // symbolic until the caller supplies the actual storage. Entry
        // tails are checked separately at the call's linear boundary.
        fn access(self: LifetimeFrame, builder: *Builder, allocator: std.mem.Allocator, first: u32) !bool {
            if (self.ranges.len < 2) return true;
            const key = for (self.ranges) |r| {
                if (r.first == first) break r.selector orelse return error.UnsupportedOpaquePayload;
            } else return error.InvalidInterface;
            if (Property.isFramePlace(key.region)) return true;
            for (self.ranges) |other| {
                if (other.first == first or !other.open) continue;
                // Direct operands use the pending write frontier. Calls
                // have already committed argument evaluation and must
                // read that version, not the preceding stream's entry.
                const busy = if (builder.streaming)
                    try builder.read(allocator, other.active, builder.effect.ports)
                else
                    builder.effect.outputs.items[other.active];
                if (busy == .no) continue;
                const term = builder.effect.nodes.items[@intFromEnum(busy)];
                if (term == .input and term.input == other.active) continue;
                const second = other.selector orelse return error.UnsupportedOpaquePayload;
                const index = try builder.effect.portIndex(allocator, &builder.scratch_index);
                if (!try builder.requireSeparate(allocator, index, .{ key, second }, .identity, self.diagnostic)) return false;
            }
            return true;
        }

        fn protect(self: LifetimeFrame, builder: *Builder, allocator: std.mem.Allocator, region: ?u32) anyerror!void {
            for (self.ranges) |range| {
                const domain: Protection = .{ .range = range, .diagnostic = self.diagnostic };
                try domain.protect(builder, allocator, region);
            }
        }
    };

    const Protection = struct {
        range: LifetimeRange,
        diagnostic: DiagnosticId,

        fn intersects(self: Protection, builder: *Builder, allocator: std.mem.Allocator, support: *LifetimeSupport, region: ?u32, active: Id) !bool {
            const ports = builder.effect.ports;
            const index = try builder.effect.portIndex(allocator, &builder.scratch_index);
            while (try support.next(allocator, builder, .observation)) |node| {
                if (node == .absent_observation) continue;
                const changed = region orelse return true;
                const captured = switch (node) {
                    .storage_identity => |port| ports[port].region,
                    // The caller cannot already point into a by-value
                    // field or lexical place introduced by this frame.
                    .input => if (Property.isFramePlace(changed)) continue else selectedStorageRegion(ports, index, node) orelse return true,
                    else => return error.InvalidInterface,
                };
                if (builder.known_alias.relation(changed, captured, .overlap)) |overlap| {
                    if (overlap) return true;
                    continue;
                }
                // Two symbolic places are not a separation proof. When
                // both roles are addressable, leave the ordinary overlap
                // requirement for the caller that binds those places.
                if (self.range.open or !builder.proves(active, true)) return true;
                const left = index.get(.{ .region = changed, .kind = .generation }) orelse return true;
                const right = index.get(.{ .region = captured, .kind = .generation }) orelse return true;
                if (!try builder.requireSeparate(allocator, index, .{ ports[left], ports[right] }, .overlap, self.diagnostic))
                    return error.RetainedLifetime;
            }
            return false;
        }

        fn protect(self: Protection, builder: *Builder, allocator: std.mem.Allocator, region: ?u32) anyerror!void {
            const ports = builder.effect.ports;
            const active = try builder.read(allocator, self.range.active, ports);
            // A composed invalidation has a caller-side obligation. Its
            // diagnostic already belongs to this frame, never to the callee.
            const binding = builder.diagnostic_binding;
            builder.diagnostic_binding = null;
            defer builder.diagnostic_binding = binding;
            const closed = builder.proves(active, false);
            var support: LifetimeSupport = .{};
            defer support.deinit(allocator);
            const unknown = self.range.open and (region == null or !Property.isFramePlace(region.?));
            var domain = false;
            if (self.range.first != self.range.active) {
                try support.add(allocator, try builder.read(allocator, self.range.first, ports));
                domain = try self.intersects(builder, allocator, &support, region, active);
            }
            if (!domain and !unknown) {
                if (closed) return;
                for (ports[self.range.first..self.range.active], self.range.first..) |property, port| {
                    if (property.kind == .reference_origin or property.kind == .remainder)
                        try support.add(allocator, try builder.read(allocator, @intCast(port), ports));
                }
                if (!try self.intersects(builder, allocator, &support, region, active)) return;
            }
            if (!try builder.recordAtomicCheck(allocator, .{
                .operand = active,
                .expected = false,
                .origin = self.diagnostic,
            })) return error.RetainedLifetime;
            // Retiring an empty domain also retires its permission to insert.
            if (domain) {
                const absent = try builder.intern(allocator, .absent_observation);
                for (self.range.first..self.range.first + 2) |port|
                    try builder.write(allocator, @intCast(port), ports[port].kind, absent);
            }
        }
    };

    pub const Opening = struct {
        root: u32,
        destination: elementary.Instruction.Bundle,
        parameters: []const elementary.Instruction.Bundle = &.{},
        missing: DiagnosticId,
        requirement: ?usize = null,
        after_close: bool = false,
        // Resolved once in the unrefined callee, before the cut.
        supply: ?Id = null,
        validation: ?elementary.Instruction.ObservationAccess.Validation = null,

        // Substitution or a refinement can renumber the ordered roots.
        // Match the consumed input, never a diagnostic or check index.
        fn forCheck(openings: []const Opening, source: *const EffectSummary, check: Check) ?*const Opening {
            if (openings.len == 0) return null;
            const port = source.requiredValue(check) orelse return null;
            for (openings) |*slot| if (slot.requirement == port) return slot;
            return null;
        }

        // A selected value is validated at its first demand. The
        // preceding checks can still fail or exclude this alternative.
        fn validate(self: Opening, allocator: std.mem.Allocator, builder: *Builder) !bool {
            // The input of an open cut is arbitrary. Its ordered
            // availability requirement will validate the selected value
            // once, at the boundary that supplies the actual occurrence.
            const rest = try builder.read(allocator, self.root, builder.effect.ports);
            if (builder.effect.nodes.items[@intFromEnum(rest)] == .input) return true;
            const coordinates = try builder.effect.portIndex(allocator, &builder.scratch_index);
            const end = try self.destination.end(builder.effect.ports.len);
            for (builder.effect.ports[self.destination.start..end]) |port| {
                if (port.kind != .reference_origin) continue;
                if (!try applyObservation(builder, allocator, coordinates, .{
                    .source = .stored(port.region),
                    .use = .{ .observe = self.validation orelse return error.InvalidInterface },
                })) return false;
            }
            return true;
        }

        // A stored reference carries an identity and its saved version.
        // Occupancy and permissions on its referent stay at the caller.
        fn detachedKind(kind: Property.Kind) !?Property.Kind {
            return switch (kind) {
                .generation => .reference_origin,
                .value_occupied, .value_custody, .generation_snapshot, .backing_valid => kind,
                .occupancy, .authority, .read_authority, .custody => null,
                else => error.UnsupportedOpaquePayload,
            };
        }

        // Load the detached value from a caller cut without testing it
        // early. Its availability is checked by the consuming operation.
        fn detach(self: Opening, allocator: std.mem.Allocator, builder: *Builder) !void {
            const graph = &builder.effect;
            const ports = graph.ports;
            // Each detached tuple consumes its own occupancy. The tail
            // represents exactly what remains after all demanded tuples.
            // Reuse a restored cut only when the old choice is unobservable.
            var tuple: Id = undefined;
            const parameter = for (self.parameters) |candidate| {
                const end = try candidate.end(ports.len);
                const occupied = for (ports[candidate.start..end], candidate.start..) |property, i| {
                    if (property.kind == .value_occupied) break i;
                } else return error.InvalidInterface;
                if (graph.outputs.items[occupied] == .no) {
                    try self.refocus(allocator, builder, candidate);
                    if (graph.outputs.items[occupied] == .no) continue;
                }
                tuple = graph.outputs.items[occupied];
                const source = graph.nodes.items[@intFromEnum(tuple)];
                if (source != .input or source.input != occupied) return error.InvalidInterface;
                break candidate;
            } else return error.UnsupportedOpaquePayload;
            const population = graph.outputs.items[self.root];
            const extent = try graph.populationExtent(population);
            if (extent.entry != self.root) return error.InvalidInterface;
            builder.beginStream();
            if (extent.count != 0) {
                // P + K = {x} + R. Keep the whole reaching population
                // as one root until a caller can supply P.
                // The input now denotes the residual after this demand.
                try builder.appendCheck(allocator, .{
                    .operand = tuple,
                    .other = population,
                    .use = .supply,
                    .expected = true,
                    .origin = null,
                });
                try builder.write(allocator, self.root, .remainder, try builder.intern(allocator, .{ .input = self.root }));
            }
            const end = try self.destination.end(ports.len);
            var target = self.destination.start;
            for (ports[parameter.start..try parameter.end(ports.len)], parameter.start..) |property, i| {
                const kind = try detachedKind(property.kind) orelse continue;
                if (target >= end or ports[target].kind != kind) return error.UnsupportedOpaquePayload;
                const value = if (kind == .reference_origin)
                    try builder.intern(allocator, .{ .storage_identity = @intCast(i) })
                else
                    try builder.read(allocator, @intCast(i), ports);
                if (kind == .value_occupied or kind == .value_custody) {
                    const empty = if (kind == .value_occupied) Id.no else try builder.intern(allocator, .vacant_custody);
                    if (try builder.read(allocator, target, ports) != empty) return error.OutstandingCustody;
                    try builder.write(allocator, @intCast(i), kind, empty);
                }
                try builder.write(allocator, target, kind, value);
                target += 1;
            }
            if (target != end) return error.UnsupportedOpaquePayload;
        }

        // An open cut denotes an arbitrary x and R with D = {x} + R.
        // We may choose again from D only if folding x restored the
        // complete input and nothing else still distinguishes x. Otherwise
        // leave its carrier empty: the ordinary availability check must fail.
        fn refocus(self: Opening, allocator: std.mem.Allocator, builder: *Builder, parameter: elementary.Instruction.Bundle) !void {
            const graph = &builder.effect;
            if (!graph.has_normal_exit) return;
            const outputs = graph.outputs.items;
            const nodes = graph.nodes.items;
            const head = nodes[@intFromEnum(outputs[self.root])];
            if (head != .member) return;
            const tail = nodes[@intFromEnum(head.member[1])];
            if (tail != .input or tail.input != self.root) return;

            const start = parameter.start;
            const end = try parameter.end(outputs.len);
            var cursor = head.member[0];
            for (graph.ports[start..end], start..) |property, i| {
                const kind = property.kind;
                const output = nodes[@intFromEnum(outputs[i])];
                switch (kind) {
                    .value_occupied => if (outputs[i] != .no or !graph.requiresValue(i)) return,
                    .value_custody => if (output != .vacant_custody) return,
                    else => if (!graph.exitForwardsEntry(i)) return,
                }
                const field = try detachedKind(kind) orelse continue;
                const part = nodes[@intFromEnum(cursor)];
                if (part != .product or part.product.kind != field) return;
                const term = nodes[@intFromEnum(part.product.parts[0])];
                if (kind == .generation) {
                    if (term != .storage_identity or term.storage_identity != i) return;
                } else if (kind != .value_occupied or part.product.parts[0] != .yes) {
                    if (term != .input or term.input != i) return;
                }
                cursor = part.product.parts[1];
            }
            if (cursor != .no) return;

            // Quantify away the choice, never any of its effects. A
            // predicate, exported observation, escaped token or late
            // alias decision on that choice would correlate both takes.
            const Probe = struct {
                first: usize,
                limit: usize,
                found: bool = false,
                pub fn visit(probe: *@This(), port: u32, _: BoundaryDependency) !void {
                    if (port >= probe.first and port < probe.limit) probe.found = true;
                }
            };
            var probe = Probe{ .first = start, .limit = end };
            var pending: std.ArrayList(Id) = .empty;
            defer pending.deinit(allocator);
            for (outputs, 0..) |out, i| {
                if (i != self.root and (i < start or i >= end)) try pending.append(allocator, out);
            }
            for (graph.checks.items) |check| {
                const term = nodes[@intFromEnum(check.operand)];
                if (check.use == .predicate and check.origin != null and term == .input and term.input >= start and term.input < end) {
                    const kind = graph.ports[term.input].kind;
                    if (kind == .value_occupied and check.expected and check.other == null) continue;
                    if (kind == .value_custody and !check.expected and check.other != null and nodes[@intFromEnum(check.other.?)] == .vacant_custody) continue;
                }
                try pending.append(allocator, check.operand);
                if (check.other) |other| try pending.append(allocator, other);
            }
            var seen = try graph.walkDependencies(allocator, &pending, &probe);
            defer seen.deinit(allocator);
            if (probe.found) return;

            outputs[self.root] = head.member[1];
            for (graph.ports[start..end], start..) |property, i| switch (property.kind) {
                .value_occupied, .value_custody => outputs[i] = try builder.intern(allocator, .{ .input = @intCast(i) }),
                else => {},
            };
        }
    };

    // A refinement retries only the unfinished cut. The arguments
    // and all previous cuts are already part of the reaching graph.
    const Frontier = struct {
        next: usize = 0,
        names: ?InvocationNames = null,
    };

    // An inserted value and the continuation may observe the same
    // freshly issued identity. Reserve one interval for both. Draws
    // created between cuts must stay outside it even after compaction.
    const InvocationNames = struct {
        base: u32,
        limit: u32,

        fn reserve(effect: *const EffectSummary, base: u32) !InvocationNames {
            var limit = base;
            for (effect.nodes.items) |original| {
                var node = original;
                if (node.identityName()) |name| {
                    const local = std.math.add(u32, base, name.*) catch return error.GraphTooLarge;
                    limit = @max(limit, std.math.add(u32, local, 1) catch return error.GraphTooLarge);
                }
            }
            return .{ .base = base, .limit = limit };
        }
    };

    pub const FlowEdge = struct {
        openings: []const Opening = &.{},

        target: usize,
        effect: ?*const EffectSummary = null,
        call_transition: ?CallTransition = null,
        /// An empty instruction stream with no callee is identity.
        accesses: []const elementary.Instruction = &.{},
        lifetimes: ?LifetimeFrame = null,

        fn additions(edge: FlowEdge) !usize {
            var n: usize = 0;
            for (edge.accesses) |op| {
                if (op.operation == .population and op.operation.population.action == .insert) n += 1;
            }
            if (edge.effect) |callee| {
                if (!callee.has_normal_exit) return 0;
                n += try callee.memberCount();
            }
            var takes: usize = 0;
            for (edge.openings) |slot| {
                if (slot.supply) |population|
                    n += (try edge.effect.?.populationExtent(population)).count;
                if (slot.parameters.len == 0) takes += 1;
            }
            return n -| takes;
        }

        // Bind once, before the edge enters the worklist. A call demands
        // tuples in check order, independently of parameter order. A draw
        // following a check on the same empty root must see a vacant slot:
        // preselecting it could make the earlier exhaustion succeed.
        pub fn bindOpenings(self: *FlowEdge, slots: []Opening) !void {
            if (self.call_transition) |call| {
                const effect = self.effect orelse return error.InvalidInterface;
                var next: usize = 0;
                for (effect.checks.items) |check| {
                    if (check.use == .supply) {
                        const tuple = effect.nodes.items[@intFromEnum(check.operand)].input;
                        for (slots[next..]) |*slot| {
                            if (slot.requirement != tuple) continue;
                            if (slot.supply != null) return error.InvalidInterface;
                            slot.supply = check.other.?;
                            break;
                        } else return error.InvalidInterface;
                        continue;
                    }
                    if (next == slots.len) continue;
                    if (check.use == .exhausted) {
                        const node = effect.nodes.items[@intFromEnum(check.operand)];
                        if (node != .input or node.input >= call.input_count) return error.InvalidInterface;
                        for (slots[next..]) |*slot| {
                            if (slot.root == call.coordinates[node.input]) slot.after_close = true;
                        }
                    }
                    const port = effect.requiredValue(check) orelse continue;
                    for (slots[next..]) |*slot| {
                        if (slot.requirement != port) continue;
                        std.mem.swap(Opening, &slots[next], slot);
                        next += 1;
                        break;
                    }
                }
                if (next != slots.len) return error.InvalidInterface;
            }
            self.openings = slots;
        }

        // Substitute only the products reaching this cut, including
        // their observations and original tokens. The input tail maps
        // to the current residual, including any earlier aliased cuts.
        fn supply(self: FlowEdge, allocator: std.mem.Allocator, builder: *Builder, opening: Opening, population: Id, frontier: *Frontier) !void {
            const effect = self.effect.?;
            const call = self.call_transition.?;
            const extent = try effect.populationExtent(population);
            const port = extent.entry orelse return error.InvalidInterface;
            if (port >= call.input_count or call.coordinates[port] != opening.root) return error.InvalidInterface;
            if (opening.after_close) return error.UnsupportedOpaquePayload;
            if (frontier.names == null)
                frontier.names = try InvocationNames.reserve(effect, builder.next_fresh);
            var roots: std.ArrayList(Id) = .empty;
            defer roots.deinit(allocator);
            try roots.append(allocator, population);
            const Inputs = struct {
                count: usize,
                fn visit(inputs: @This(), key: u32, _: BoundaryDependency) !void {
                    if (key >= inputs.count) return error.InvalidInterface;
                }
            };
            var live = try effect.walkDependencies(allocator, &roots, Inputs{ .count = call.input_count });
            defer live.deinit(allocator);
            builder.beginStream();
            const entry = builder.previous.items;
            _ = try builder.effect.portIndex(allocator, &builder.scratch_index);
            var terms = try builder.copyTerms(allocator, effect, call.coordinates, entry, .{ .live = live }, .{
                .input_count = call.input_count,
                .diagnostic = call.result_vacancy,
                .origins = call.origins,
                .population_names = frontier.names,
            });
            defer terms.deinit(allocator);
            try terms.connectEntries(builder, allocator, entry);
            _ = try terms.reduce(builder, allocator);
            try builder.write(allocator, opening.root, .remainder, terms.root(population));
            try builder.flush(allocator);
        }

        // A run of ordinary demands advances one permutation. A new
        // supply may depend on a previous rank. Seal that producer before
        // any query can require its refinement.
        fn openPopulations(self: FlowEdge, allocator: std.mem.Allocator, prefix: *const EffectSummary, demand: *?Draw.Request, frontier: *Frontier) !EffectSummary {
            var builder = try Builder.open(allocator, prefix);
            defer builder.deinit(allocator);
            builder.demand = demand;
            if (frontier.next == 0) {
                if (self.call_transition) |call| {
                    builder.lifetimes = self.lifetimes;
                    for ([_][]const elementary.Instruction{ self.accesses, call.arguments }) |ops| {
                        builder.instructionsFrom(allocator, ops) catch |err| switch (err) {
                            error.RetainedLifetime => builder.stop(),
                            else => return err,
                        };
                    }
                    builder.lifetimes = null;
                }
            }
            const start = frontier.next;
            while (frontier.next < self.openings.len) : (frontier.next += 1) {
                const opening = &self.openings[frontier.next];
                try builder.flush(allocator);
                if (!builder.effect.has_normal_exit) break;
                if (opening.supply) |population| {
                    if (frontier.next != start and builder.effect.has_draws) break;
                    try self.supply(allocator, &builder, opening.*, population, frontier);
                }
                try self.openPopulation(allocator, &builder, opening);
            }
            return builder.freeze(allocator);
        }

        fn openPopulation(self: FlowEdge, allocator: std.mem.Allocator, builder: *Builder, opening: *const Opening) !void {
            const prefix = &builder.effect;
            // Bind an empty carrier to the ordinary occupancy check in
            // the callee. Earlier guards can still disable this path.
            if (opening.requirement) |guard| {
                const call = self.call_transition orelse return error.InvalidInterface;
                if (guard >= call.input_count) return error.InvalidInterface;
                const actual = call.coordinates[guard];
                const end = try opening.destination.end(prefix.ports.len);
                if (actual < opening.destination.start or actual >= end or prefix.ports[actual].kind != .value_occupied) return error.InvalidInterface;
                if (opening.after_close or prefix.outputs.items[opening.root] == .no) {
                    if (prefix.outputs.items[actual] != .no) return error.InvalidInterface;
                    return;
                }
            }
            // The reaching version determines the cut. Exhaustion can
            // make a caller-relative population concrete mid-function.
            if ((try prefix.populationExtent(prefix.outputs.items[opening.root])).entry != null) {
                try opening.detach(allocator, builder);
            } else {
                try builder.instructionsFrom(allocator, &.{.{
                    .operation = .{ .population = .{ .root = opening.root, .action = .{ .take = opening.destination } } },
                    .diagnostic = opening.missing,
                }});
                if (builder.effect.has_normal_exit and opening.requirement == null and opening.validation != null and
                    !try opening.validate(allocator, builder)) builder.stop();
            }
        }

        fn extend(self: FlowEdge, allocator: std.mem.Allocator, builder: *Builder) !bool {
            builder.lifetimes = self.lifetimes;
            defer builder.lifetimes = null;
            try builder.instructionsFrom(allocator, self.accesses);
            if (self.call_transition) |call| {
                if (builder.effect.has_normal_exit) try call.extend(allocator, builder, self.effect.?, self.openings);
                return true;
            }
            const effect = self.effect orelse return true;
            if (effect.identity or !builder.effect.has_normal_exit) return true;
            try builder.flush(allocator);
            if (builder.effect.excludesSuccessor(effect)) return false;
            if (!builder.effect.provesChecks(effect))
                try effect.extendTerms(allocator, builder, null, null, null, null, null);
            return true;
        }

        const Path = struct { target: usize, effect: EffectSummary };

        fn applyPath(self: FlowEdge, allocator: std.mem.Allocator, incoming: *const EffectSummary, linear: []const ?*const FlowEdge, cyclic: bool, demand: *?Draw.Request) !?Path {
            var edge = self;
            // Traversing empty control flow needs neither a mutable copy
            // nor a new publication. An empty call may still bind results.
            while (edge.openings.len == 0 and edge.accesses.len == 0 and edge.call_transition == null and
                (edge.effect == null or edge.effect.?.identity))
            {
                const next = if (linear.len == 0) null else linear[edge.target];
                edge = if (next) |step| step.* else return .{ .target = edge.target, .effect = incoming.share() };
            }
            var builder = try Builder.open(allocator, incoming);
            defer builder.deinit(allocator);
            builder.demand = demand;
            // Bound temporary history even on long straight-line paths.
            // Charge a rebuild to at least one previous graph of new nodes.
            var budget = builder.effect.nodes.items.len *| 2;
            while (builder.effect.has_normal_exit) {
                const reachable = edge.extend(allocator, &builder) catch |err| switch (err) {
                    error.RetainedLifetime => {
                        builder.stop();
                        break;
                    },
                    else => return err,
                };
                if (!reachable) return null;
                if (!builder.effect.has_normal_exit or builder.effect.has_draws or linear.len == 0) break;
                const next = linear[edge.target] orelse break;
                if (builder.effect.nodes.items.len >= budget) {
                    var cut = try builder.freeze(allocator);
                    defer cut.deinit(allocator);
                    builder = try Builder.open(allocator, &cut);
                    budget = builder.effect.nodes.items.len *| 2;
                }
                edge = next.*;
            }
            // Fresh checks alone must not accumulate one new binder
            // per iteration. Resolve these before header inclusion.
            if (cyclic and builder.effect.has_normal_exit and builder.effect.has_draws) {
                for (builder.effect.checks.items) |check| {
                    if (builder.drawOperand(check.operand, check.other)) |draw| return builder.distinguish(draw);
                }
            }
            return .{ .target = edge.target, .effect = try builder.freeze(allocator) };
        }
    };

    // A private storage name is bound in the current graph. A
    // transposition changes every coordinate, occurrence in a check
    // and saved selection together. It cannot change any entry name.
    const Exchange = struct { a: u32, b: u32 };

    fn projectFrame(self: *const EffectSummary, allocator: std.mem.Allocator, coordinates: *const Coordinates, exchanges: []const Exchange, dead: ?std.DynamicBitSetUnmanaged) !EffectSummary {
        if (exchanges.len == 0 and dead == null) return self.share();
        const permutation = try allocator.alloc(u32, self.ports.len);
        defer allocator.free(permutation);
        for (self.ports, permutation, 0..) |property, *slot, i| {
            slot.* = @intCast(i);
            for (exchanges) |swap| {
                const other = if (property.region == swap.a) swap.b else if (property.region == swap.b) swap.a else continue;
                slot.* = coordinates.get(.{ .region = other, .kind = property.kind }) orelse return error.InvalidInterface;
                break;
            }
        }
        if (exchanges.len != 0) for (self.nodes.items) |node| {
            if (node == .input and permutation[node.input] != node.input) return error.UnsupportedStorageEstablishment;
        };
        // Disjoint swaps are their own inverse.
        return self.composeTerms(allocator, self.ports, permutation, null, null, .{
            .producers = permutation,
            .framed = &.{},
            .dead = dead,
        }, null, null);
    }

    // Only the private part of a frame has a last use. Future calls can
    // select storage indirectly, so a place, a grant or a linear duty is
    // never a scratch register. An observation *value* can die even if
    // another copy of its snapshot is still live.
    const Continuation = struct {
        ports: []const Property,
        index: *const Coordinates,
        last: []usize,
        position: usize = 0,

        fn touch(self: Continuation, region: u32) void {
            inline for (.{ .reference_origin, .generation_snapshot, .backing_valid, .acquisition_origin, .local_control, .variant_tag, .occupancy, .value_occupied, .custody, .value_custody }) |kind| {
                if (self.index.get(.{ .region = region, .kind = kind })) |i| self.last[i] = @max(self.last[i], self.position);
            }
        }

        fn member(self: Continuation, first: ?*const Member) void {
            var next = first;
            while (next) |path| : (next = path.next) {
                // A late selection can read any matching slot in the
                // structural layout. A named input is already public.
                for (path.values) |leaf| {
                    if (leaf.projections.len < path.path.len) continue;
                    if (path.matches(leaf, leaf.projections.len - path.path.len)) self.touch(leaf.property.region);
                }
            }
        }

        fn observation(self: Continuation, source: elementary.ObservationSource) void {
            self.touch(source.region);
            self.touch(source.observation.region);
            if (source.bundle_region) |region| self.touch(region);
            self.member(source.through);
            if (source.projection) |projection| self.member(projection.member);
        }

        fn useBundle(self: Continuation, bundle: elementary.Instruction.Bundle) !void {
            @memset(self.last[bundle.start..try bundle.end(self.last.len)], self.position);
        }

        fn stream(self: Continuation, instructions: []const elementary.Instruction) error{InvalidInterface}!void {
            for (instructions) |instruction| switch (instruction.operation) {
                .population => |op| switch (op.action) {
                    .begin, .require_empty => {},
                    .insert => |from| try self.useBundle(from),
                    .take => |to| try self.useBundle(to),
                },
                .property => |op| {
                    self.touch(op.target.region);
                    self.touch(op.operand().region);
                    if (op.other) |other| self.touch(other.region);
                },
                .observe => |op| {
                    self.observation(op.source);
                    self.touch(op.destination);
                    switch (op.mode) {
                        .restrict, .select_slot => |source| self.observation(source),
                        .borrow => |loan| self.observation(loan.bound),
                        .copy, .share, .move, .lifetime => {},
                    }
                },
                .access_observation => |op| {
                    self.observation(op.source);
                    if (op.witness) |witness| {
                        self.touch(witness.target);
                        if (witness.bound) |bound| self.touch(bound);
                    }
                    switch (op.use) {
                        .write => |write| try self.stream(write.operands),
                        .available => |query| self.member(query.member),
                        .read, .observe, .commit => {},
                    }
                },
                .reflect_projection => |op| {
                    for (op.containers) |region| self.touch(region.region);
                    self.touch(op.source.region);
                    self.touch(op.target.region);
                },
                .require_separation => |op| for (op.operands) |operand| self.touch(operand.region),
                .establish_storage => |op| self.touch(op.region),
                .loan => |loan| for (loan.grants()) |grant| self.touch(grant.region),
                .require_entry => |req| self.touch(req.region),
                .retire_storage => |region| self.touch(region),
                inline .open_lexical_storage, .end_storage_lifetime => |op| self.touch(op.region),
                .stop => {},
            };
        }

        pub fn visit(self: Continuation, port: u32, _: BoundaryDependency) !void {
            if (port >= self.ports.len) return error.InvalidInterface;
            self.touch(self.ports[port].region);
        }

        fn scan(self: Continuation, allocator: std.mem.Allocator, edges: []const FlowEdge) !void {
            for (edges) |edge| {
                for (edge.openings) |opening| {
                    try self.useBundle(opening.destination);
                    for (opening.parameters) |parameter| {
                        @memset(self.last[parameter.start..try parameter.end(self.last.len)], std.math.maxInt(usize));
                    }
                }
                try self.stream(edge.accesses);
                if (edge.lifetimes) |life| for (life.ranges) |frame| {
                    const last = if (frame.open) std.math.maxInt(usize) else self.position;
                    self.last[frame.active] = last;
                    // The union of possible anchors suffices for a lifetime
                    // check. Keep the observations alive without forcing a
                    // correlated choice until an operation selects a value.
                    @memset(self.last[frame.first..frame.active], last);
                };
                if (edge.call_transition) |call| {
                    if (call.staging) |staging| self.touch(staging);
                    try self.stream(call.arguments);
                    for (call.coordinates) |port| if (port < self.ports.len) try self.visit(port, .entry_value);
                    for (call.origins) |maybe| if (maybe) |source| {
                        self.touch(source.origin.region);
                        self.member(source.through);
                        self.member(source.member);
                    };
                    try self.stream(call.continuation);
                } else if (edge.effect) |effect| {
                    if (effect.identity) continue;
                    var pending: std.ArrayList(Id) = .empty;
                    defer pending.deinit(allocator);
                    for (effect.outputs.items, 0..) |out, i| {
                        if (effect.exitForwardsEntry(i)) continue;
                        self.touch(self.ports[i].region);
                        try pending.append(allocator, out);
                    }
                    var seen = try effect.walkEntryDependencies(allocator, &pending, false, self);
                    seen.deinit(allocator);
                }
            }
        }

        fn forget(self: Continuation, allocator: std.mem.Allocator, start: usize, effect: *const EffectSummary) !EffectSummary {
            var dead = try std.DynamicBitSetUnmanaged.initEmpty(allocator, self.ports.len);
            defer dead.deinit(allocator);
            var vacant: std.ArrayList(usize) = .empty;
            defer vacant.deinit(allocator);
            var active: std.ArrayList(usize) = .empty;
            defer active.deinit(allocator);
            for (self.ports[start..], start..) |property, i| {
                if (self.last[i] >= self.position) continue;
                const region = property.region;
                switch (property.kind) {
                    // These slots have no storage identity. Cleanup tests,
                    // forwarded inputs and saved copies are uses like any other.
                    .local_control, .variant_tag => if (!effect.exitIsBooleanConstant(i, false)) {
                        dead.set(i);
                    },
                    .reference_origin => {
                        if (self.index.contains(.{ .region = region, .kind = .generation })) continue;
                        const saved = self.index.get(.{ .region = region, .kind = .generation_snapshot }) orelse continue;
                        if (saved < start) continue;
                        for ([_]usize{ i, saved }) |slot| {
                            if (effect.nodes.items[@intFromEnum(effect.outputs.items[slot])] != .absent_observation) dead.set(slot);
                        }
                        // A detached backing bit belongs to this snapshot.
                        // Retaining it alone would keep a dead choice live.
                        if (self.index.get(.{ .region = region, .kind = .backing_valid })) |backing| {
                            if (backing >= start and !effect.exitIsBooleanConstant(backing, false)) dead.set(backing);
                        }
                    },
                    .acquisition_origin => {
                        if (!Property.isLexicalRegion(region)) continue;
                        // Only the non-consumable provenance of retired
                        // storage can die. Keep every slot, its generation
                        // and outstanding grants, even after retirement.
                        if (try CallTransition.retired(allocator, effect, self.index, region)) {
                            if (effect.nodes.items[@intFromEnum(effect.outputs.items[i])] != .absent_receipt) dead.set(i);
                            try vacant.append(allocator, i);
                        } else try active.append(allocator, i);
                    },
                    else => {},
                }
            }
            // Pack anonymous live places into the first available
            // coordinates. Never coalesce two places or independently
            // rename the two halves of a saved observation.
            var exchanges: std.ArrayList(Exchange) = .empty;
            defer exchanges.deinit(allocator);
            for (vacant.items) |to| {
                const from = active.pop() orelse break;
                if (from < to) break;
                try exchanges.append(allocator, .{ .a = self.ports[from].region, .b = self.ports[to].region });
            }
            return effect.projectFrame(allocator, self.index, exchanges.items, if (dead.count() != 0) dead else null);
        }
    };

    // A choice correlates detached values (local or returned). Its
    // selector is fresh per invocation. Both outcomes must preserve
    // checks and all other roots up to a single renaming.
    const ValueChoice = struct {
        // Eligibility depends on the role of the root. The terms
        // underneath can themselves contain symbolic alias decisions.
        fn candidate(property: Property, node: Node) bool {
            if (node == .draw) return false;
            return switch (property.kind) {
                .reference_origin, .generation_snapshot, .backing_valid, .custody, .value_custody, .local_control, .variant_tag, .occupancy, .value_occupied => true,
                else => false,
            };
        }

        fn merge(allocator: std.mem.Allocator, left: *const EffectSummary, right: *const EffectSummary, visible: usize, coordinates: ?*const Coordinates) !?EffectSummary {
            if (left.checks.items.len != right.checks.items.len) return null;
            var scratch: ?Coordinates = null;
            defer if (scratch) |*index| index.deinit(allocator);
            const index = coordinates orelse try left.portIndex(allocator, &scratch);
            var different = try std.DynamicBitSetUnmanaged.initEmpty(allocator, left.ports.len);
            defer different.deinit(allocator);
            for (left.outputs.items[visible..], right.outputs.items[visible..], left.ports[visible..], visible..) |a, b, prop, i| {
                const lhs = left.nodes.items[@intFromEnum(a)];
                const rhs = right.nodes.items[@intFromEnum(b)];
                if (!candidate(prop, lhs) or !candidate(prop, rhs)) continue;
                if (Closure.sameEntryTerm(left, a, right, b)) continue;
                // Only a detached observation is read exclusively via
                // its register. Physical backing can be read via aliases.
                switch (prop.kind) {
                    .reference_origin, .generation_snapshot, .backing_valid => {
                        if (index.contains(.{ .region = prop.region, .kind = .generation }) or
                            !index.contains(.{ .region = prop.region, .kind = .reference_origin })) continue;
                    },
                    else => {},
                }
                if (prop.storageKind() != null) {
                    if (!Property.isLexicalRegion(prop.region) or index.contains(.{ .region = prop.region, .kind = .acquisition_origin })) continue;
                    if (!left.hasNoStorageIdentity(prop.region) or !right.hasNoStorageIdentity(prop.region)) continue;
                }
                different.set(i);
            }
            if (different.count() == 0) return null;
            // The common roots determine which names the arms share.
            // In particular a saved generation can name a current place,
            // a retired version, or a token also appearing in a check.
            var names: Renaming = .{};
            defer names.deinit(allocator);
            if (!try left.compareRoots(allocator, right, true, .{ .private = different, .names = &names })) return null;
            var builder = try Builder.init(allocator, left.ports, left);
            defer builder.deinitScratch(allocator);
            errdefer builder.effect.deinit(allocator);
            var prior = try builder.importPrefix(allocator, left);
            defer prior.terms.deinit(allocator);
            if (!prior.passes) return error.InvalidInterface;
            var sibling = try builder.copyTerms(allocator, right, null, null, .{ .sibling = &names }, null);
            defer sibling.deinit(allocator);
            _ = try sibling.reduce(&builder, allocator);
            var decision: ?u32 = null;
            for (left.outputs.items, right.outputs.items, 0..) |root, alternate, slot| {
                var value = prior.terms.root(root);
                const other = sibling.root(alternate);
                if (different.isSet(slot) and value != other) {
                    if (decision == null) decision = try builder.freshName();
                    value = try Draw.project(&builder, allocator, decision.?, 0, &.{ value, other });
                }
                try builder.appendOutput(allocator, value);
            }
            return try builder.seal(allocator);
        }

        fn factor(allocator: std.mem.Allocator, effects: *Closure, visible: usize, index: ?*const Coordinates) !void {
            if (effects.effects.items.len < 2) return;
            // One pending sibling per boundary. Missing a partner
            // costs sharing only. A hash hit never proves equivalence.
            var pairs: std.AutoHashMapUnmanaged(u64, usize) = .empty;
            defer pairs.deinit(allocator);
            var removed = try std.DynamicBitSetUnmanaged.initEmpty(allocator, effects.effects.items.len);
            defer removed.deinit(allocator);
            for (effects.effects.items, 0..) |*path, i| {
                if (!path.has_normal_exit) continue;
                const key = try path.hashBoundary(allocator, visible);
                if (pairs.fetchRemove(key)) |prior| {
                    const other = &effects.effects.items[prior.value];
                    if (try merge(allocator, other, path, visible, index)) |combined| {
                        other.deinit(allocator);
                        other.* = combined;
                        removed.set(i);
                        continue;
                    }
                }
                try pairs.put(allocator, key, i);
            }
            effects.removeMarked(allocator, removed);
        }
    };

    /// Publish all returning effects and reachable failures of a graph.
    /// Edges use the flow interface. A call binds its separate
    /// callee interface to the reaching state before composing.
    pub fn closeFlow(allocator: std.mem.Allocator, ports: []const Property, edges: []const []const FlowEdge, entry: usize, exit: usize) !Closure {
        return closeFrame(allocator, ports, ports.len, edges, entry, exit);
    }

    pub fn closeFrame(allocator: std.mem.Allocator, ports: []const Property, visible: usize, edges: []const []const FlowEdge, entry: usize, exit: usize) !Closure {
        if (visible > ports.len) return error.InvalidInterface;
        if (entry >= edges.len or exit >= edges.len or edges[exit].len != 0)
            return error.InvalidInterface;
        // A flow has one immutable interface. Check each edge once,
        // before any symbolic alternative enters the worklist.
        for (edges) |outgoing| for (outgoing) |edge| {
            if (edge.target >= edges.len) return error.InvalidInterface;
            for (edge.openings, 0..) |opening, i| {
                for (edge.openings[0..i]) |earlier| {
                    if (earlier.destination.start == opening.destination.start) return error.InvalidInterface;
                }
                if (opening.root >= ports.len or ports[opening.root].kind != .remainder) return error.InvalidInterface;
                _ = try opening.destination.end(ports.len);
            }
            if (edge.lifetimes) |life| for (life.ranges) |frame| {
                if (frame.active >= ports.len or frame.first > frame.active or ports[frame.active].kind != .local_control)
                    return error.InvalidInterface;
                if (frame.first < frame.active and (frame.active - frame.first < 2 or
                    ports[frame.first].kind != .reference_origin or ports[frame.first + 1].kind != .generation_snapshot or
                    ports[frame.first].region != ports[frame.first + 1].region)) return error.InvalidInterface;
            };
            if (edge.effect) |effect| {
                if (edge.call_transition == null and !sameInterface(ports, effect.ports))
                    return error.InvalidInterface;
            } else if (edge.call_transition != null) return error.InvalidInterface;
        };
        // A block whose predecessors have all been processed can reduce
        // its incoming alternatives before any successor sees them.
        const incoming = try allocator.alloc(usize, edges.len);
        defer allocator.free(incoming);
        @memset(incoming, 0);
        for (edges) |outgoing| for (outgoing) |edge| {
            incoming[edge.target] += 1;
        };
        // The intermediate header may be skipped only with a unique
        // predecessor and one outgoing edge. Lifetime checks read the
        // current versions directly, including pending writes on this path.
        const linear = try allocator.alloc(?*const FlowEdge, edges.len);
        defer allocator.free(linear);
        for (edges, incoming, linear) |outgoing, count, *next| {
            next.* = if (count == 1 and outgoing.len == 1 and outgoing[0].openings.len == 0 and
                (outgoing[0].effect == null or !outgoing[0].effect.?.has_draws)) &outgoing[0] else null;
        }
        var order: std.ArrayList(usize) = .empty;
        defer order.deinit(allocator);
        for (incoming, 0..) |count, block|
            if (count == 0) try order.append(allocator, block);
        var ordered: usize = 0;
        while (ordered < order.items.len) : (ordered += 1) {
            for (edges[order.items[ordered]]) |edge| {
                incoming[edge.target] -= 1;
                if (incoming[edge.target] == 0) try order.append(allocator, edge.target);
            }
        }

        // Exact finite fragment. Removing cycles of nonpositive net
        // change leaves a simple path with at least as many members.
        // Bound its positive variation from the actual effects, including
        // multi-member callees. A larger reachable prefix needs an inductive
        // invariant. Never silently truncate it or certify a fixed point.
        const cyclic_population = order.items.len < edges.len and for (ports) |port| {
            if (port.kind == .remainder) break true;
        } else false;
        var variation: usize = 0;
        if (cyclic_population) {
            for (edges) |outgoing| {
                var gain: usize = 0;
                for (outgoing) |edge| gain = @max(gain, try edge.additions());
                variation += gain;
            }
        }
        linear[entry] = null;
        for (incoming, linear) |count, *next| {
            if (count != 0) next.* = null;
        }
        // Numbered blocks form a topological prefix. A mention anywhere
        // in the residual cyclic graph keeps the value across every cut.
        // This is a conservative last use, with one number per port.
        var coordinates = try indexPorts(allocator, if (visible == ports.len) &.{} else ports);
        defer coordinates.deinit(allocator);
        const last = try allocator.alloc(usize, coordinates.count());
        defer allocator.free(last);
        @memset(last, 0);
        var continuation: Continuation = .{ .ports = ports, .index = &coordinates, .last = last };
        if (last.len != 0) {
            for (order.items, 1..) |block, position| {
                continuation.position = position;
                try continuation.scan(allocator, edges[block]);
            }
            continuation.position = order.items.len + 1;
            // A public name pins the entire region, even if a private
            // property of that region is laid out later in the frame.
            for (ports[0..visible]) |port| continuation.touch(port.region);
            for (incoming, 0..) |count, block| {
                if (count != 0) try continuation.scan(allocator, edges[block]);
            }
        }

        const Header = struct {
            effects: Closure = .{},
            index: EffectIndex = .empty,
            singleton: bool = false,
        };
        const headers = try allocator.alloc(Header, edges.len);
        @memset(headers, .{});
        defer {
            for (headers) |*header| {
                header.effects.deinit(allocator);
                header.index.deinit(allocator);
            }
            allocator.free(headers);
        }
        var result: Closure = .{};
        errdefer result.deinit(allocator);
        var results: EffectIndex = .empty;
        defer results.deinit(allocator);
        const Visit = struct { block: usize, alternative: usize };
        var stop = try disabledEffect(allocator, ports);
        defer stop.deinit(allocator);
        var work: std.ArrayList(Visit) = .empty;
        defer work.deinit(allocator);
        try headers[entry].effects.appendDistinct(allocator, &headers[entry].index, try publishIdentity(allocator, ports));
        var cursor: usize = 0;
        var solving_cycles = false;
        while (true) {
            const visit = work.pop() orelse schedule: {
                if (cursor < order.items.len) {
                    const block = order.items[cursor];
                    cursor += 1;
                    const effects = &headers[block].effects;
                    if (last.len != 0 and effects.hasAlternatives()) {
                        continuation.position = if (block == exit) order.items.len + 1 else cursor;
                        var joined: Closure = .{};
                        errdefer joined.deinit(allocator);
                        var index: EffectIndex = .empty;
                        defer index.deinit(allocator);
                        for (effects.effects.items) |*path|
                            try joined.appendDistinct(allocator, &index, try continuation.forget(allocator, visible, path));
                        effects.deinit(allocator);
                        effects.* = joined;
                    }
                    try effects.reduceAlternatives(allocator);
                    if (last.len != 0 and block != exit) try ValueChoice.factor(allocator, effects, visible, &coordinates);
                    // This is the complete acyclic frontier. Remember its
                    // shape before consuming individual alternatives.
                    headers[block].singleton = !effects.hasAlternatives();
                    headers[block].index.deinit(allocator);
                    headers[block].index = .empty;
                    for (effects.effects.items, 0..) |_, alternative|
                        try work.append(allocator, .{ .block = block, .alternative = alternative });
                    continue;
                }
                if (!solving_cycles) {
                    solving_cycles = true;
                    for (headers, incoming, 0..) |header, count, block| {
                        if (count == 0) continue;
                        for (header.effects.effects.items, 0..) |_, alternative|
                            try work.append(allocator, .{ .block = block, .alternative = alternative });
                    }
                    continue;
                }
                break :schedule null;
            } orelse break;
            const header = &headers[visit.block];
            const paths = &header.effects.effects;
            // Only cyclic headers need earlier paths for subsumption.
            // Acyclic alternatives leave in reverse order and can transfer
            // ownership immediately, while successors are still being built.
            if (!solving_cycles) std.debug.assert(visit.alternative + 1 == paths.items.len);
            var prefix = if (solving_cycles) paths.items[visit.alternative].share() else paths.pop().?;
            defer prefix.deinit(allocator);
            if (paths.items.len == 0) paths.clearAndFree(allocator);
            if (visit.block == exit) {
                // Return is a change of coordinates, not an observation.
                try result.appendDistinct(allocator, &results, prefix.share());
                continue;
            }
            if (edges[visit.block].len == 0) {
                try result.appendDistinct(allocator, &results, try prefix.thenCompatible(allocator, &stop, null));
                continue;
            }
            for (edges[visit.block]) |edge| {
                // Operate on the reaching version. Opening can query a
                // previous choice and introduces a new binder, so finish
                // that cut before the rest of the edge can demand it.
                var inputs = Draw.Refinements{
                    .first = prefix.share(),
                    .callee = if (edge.effect != null and edge.effect.?.has_draws) edge.effect.?.share() else null,
                };
                defer inputs.deinit(allocator);
                while (try inputs.next(allocator)) |cut| {
                    var state = cut;
                    defer state.deinit(allocator);
                    if (!state.has_normal_exit) {
                        try result.appendDistinct(allocator, &results, state.share());
                        continue;
                    }
                    var request: ?Draw.Request = null;
                    var step = edge;
                    if (inputs.callee) |*callee| step.effect = callee;
                    if (inputs.frontier.next < step.openings.len) {
                        var frontier = inputs.frontier;
                        inputs.first = step.openPopulations(allocator, &state, &request, &frontier) catch |err| switch (err) {
                            error.ResolveDraw => {
                                try inputs.demand(allocator, &state, request.?);
                                continue;
                            },
                            else => return err,
                        };
                        inputs.frontier = frontier;
                        continue;
                    }
                    if (step.openings.len != 0) {
                        if (step.call_transition) |*call| {
                            step.accesses = &.{};
                            call.arguments = &.{};
                            call.population_names = inputs.frontier.names;
                        }
                    }
                    const path = step.applyPath(allocator, &state, if (header.singleton) linear else &.{}, solving_cycles, &request) catch |err| switch (err) {
                        error.ResolveDraw => {
                            try inputs.demand(allocator, &state, request.?);
                            continue;
                        },
                        else => return err,
                    } orelse continue;
                    var next = path.effect;
                    defer next.deinit(allocator);
                    if (!next.has_normal_exit) {
                        try result.appendDistinct(allocator, &results, next.share());
                        continue;
                    }
                    if (solving_cycles and cyclic_population and try next.memberCount() > variation)
                        return error.UnsupportedPopulationGrowth;
                    const target = &headers[path.target];
                    const index = target.effects.effects.items.len;
                    // A header compares the entire binder, including
                    // its column order and remaining ranks, up to renaming.
                    // A new opening issues a new name, never a site id.
                    try target.effects.appendDistinct(allocator, &target.index, next.share());
                    if (!solving_cycles) continue;
                    if (target.effects.effects.items.len != index) {
                        try work.append(allocator, .{ .block = path.target, .alternative = index });
                    } else {
                        // This path stops expanding at a covered state. Even if
                        // the cycle never exits, the full prefix can fail. The
                        // callee alone cannot describe argument, binding or
                        // continuation checks. Project the composed path here.
                        try result.appendDistinct(allocator, &results, try next.thenCompatible(allocator, &stop, null));
                    }
                }
            }
        }
        try result.reduceAlternatives(allocator);
        return result;
    }

    fn closeIterations(allocator: std.mem.Allocator, ports: []const Property, arms: []const *const EffectSummary) !Closure {
        var closure: Closure = .{};
        errdefer closure.deinit(allocator);
        var index: EffectIndex = .empty;
        defer index.deinit(allocator);
        try closure.appendDistinct(allocator, &index, try publishIdentity(allocator, ports));
        for (arms) |arm| try closure.effects.items[0].checkInterface(arm);
        var head: usize = 0;
        while (head < closure.effects.items.len) : (head += 1) {
            if (!closure.effects.items[head].has_normal_exit) continue;
            for (arms) |arm| {
                const next = try closure.effects.items[head].thenCompatible(allocator, arm, null);
                try closure.appendDistinct(allocator, &index, next);
            }
        }
        try closure.reduceAlternatives(allocator);
        return closure;
    }

    // A union containing the zero-step effect and closed under all
    // body arms covers every finite iteration, including failures.
    fn coversIterations(allocator: std.mem.Allocator, arms: []const *const EffectSummary, effects: []const *const EffectSummary) !bool {
        for (effects) |effect| {
            if (effect.identity) break;
        } else return false;

        var union_: Closure = .{};
        defer union_.deinit(allocator);
        var index: EffectIndex = .empty;
        defer index.deinit(allocator);
        for (effects) |effect| try union_.appendDistinct(allocator, &index, effect.share());

        for (union_.effects.items) |*effect| {
            if (!effect.has_normal_exit) continue;
            for (arms) |arm| {
                var next = try effect.then(allocator, arm);
                defer next.deinit(allocator);
                if (try union_.uncoveredKey(allocator, &index, &next) != null) return false;
            }
        }
        return true;
    }

    fn sameIdentityCheck(self: *const EffectSummary, allocator: std.mem.Allocator, previous: Check, current: Check) !bool {
        var left_check = [_]Check{previous};
        var right_check = [_]Check{current};
        // The earlier diagnostic wins whenever both checks would
        // fail, so only their predicates participate in equivalence.
        right_check[0].origin = previous.origin;
        const left: EffectSummary = .{
            .ports = self.ports,
            .nodes = self.nodes,
            .checks = .fromOwnedSlice(&left_check),
            .boolean_interface = false,
        };
        var right = left;
        right.checks = .fromOwnedSlice(&right_check);
        return left.sameEffect(allocator, &right);
    }

    fn sameCheckPrefix(self: *const EffectSummary, allocator: std.mem.Allocator, count: usize, other: *const EffectSummary, other_count: usize) !bool {
        const left: EffectSummary = .{ .ports = self.ports, .nodes = self.nodes, .checks = .fromOwnedSlice(self.checks.items[0..count]) };
        const right: EffectSummary = .{ .ports = other.ports, .nodes = other.nodes, .checks = .fromOwnedSlice(other.checks.items[0..other_count]) };
        return left.sameEffect(allocator, &right);
    }

    // Structural equivalence of the published roots proves equality of
    // transitions and first diagnostics for every admissible entry.
    fn sameEffect(self: *const EffectSummary, allocator: std.mem.Allocator, other: *const EffectSummary) !bool {
        return self.compareRoots(allocator, other, true, null);
    }

    // Only positive, direct demands on the entry state commute. A guard,
    // a receipt event or any computed operand ends this prefix.
    fn entryDemand(self: *const EffectSummary, check: Check) ?struct { u32, ?u32 } {
        if ((check.use != .predicate and check.use != .authorization) or check.origin == null or !check.expected) return null;
        const operand = self.nodes.items[@intFromEnum(check.operand)];
        if (operand != .input) return null;
        const kind = self.ports[operand.input].kind;
        if (check.other) |id| {
            const peer = self.nodes.items[@intFromEnum(id)];
            if (peer != .input or !kind.isGeneration() or !self.ports[peer.input].kind.isGeneration()) return null;
            return .{ operand.input, peer.input };
        }
        return switch (kind) {
            .occupancy, .value_occupied, .authority, .read_authority, .backing_valid => .{ operand.input, null },
            else => null,
        };
    }

    /// A named capture bound must be enforced by the dispatch graph
    /// itself. Only unconditional checks on the same entry observation
    /// qualify. A logical grant alone cannot authorize a physical access.
    pub fn checksEntryAccess(self: *const EffectSummary, region: u32, write: bool) bool {
        var current = false;
        var required = std.EnumSet(Property.Kind).initMany(&.{ .backing_valid, .occupancy, .read_authority });
        if (write) required.insert(.authority);
        for (self.checks.items) |check| {
            const demand = self.entryDemand(check) orelse break;
            const port = self.ports[demand[0]];
            if (check.use != .predicate or port.region != region) continue;
            if (demand[1]) |i| {
                const peer = self.ports[i];
                if (peer.region == region and ((port.kind == .generation and peer.kind == .generation_snapshot) or
                    (peer.kind == .generation and port.kind == .generation_snapshot))) current = true;
            } else required.remove(port.kind);
            if (current and required.count() == 0) return true;
        }
        return false;
    }

    /// An erased receiver can implement a complete outcome without
    /// any captures. The layout admits either the entire declared
    /// reference frame or none of it. One identity witnesses that
    /// distinction, independently of its lifetime or access grants.
    pub const CaptureFrame = struct {
        first: u32,
        end: u32,
        anchor: u32,

        // A directly held capability is both the returned receiver
        // and the terminal grant. Only its entry identity is shared.
        direct: ?u32 = null,

        pub fn source(role: CaptureFrame, index: usize) usize {
            return if (index < role.first) index else index + (role.end - role.first);
        }

        fn contains(role: CaptureFrame, i: u32) bool {
            return role.first <= i and i < role.end;
        }

        /// The same relation is used to prove an implementation and to
        /// dispatch through a symbolic receiver. First try the entire DAG.
        /// If a factored discriminant exports the capture on only some
        /// rows, specialize that binder alone, including all its columns.
        pub fn omitted(role: CaptureFrame, allocator: std.mem.Allocator, effects: []const EffectSummary, result_start: usize, target: ?[]const Property) !Closure {
            var result: Closure = .{};
            errdefer result.deinit(allocator);
            var index: EffectIndex = .empty;
            defer index.deinit(allocator);
            for (effects) |*effect| {
                if (!effect.has_normal_exit) continue;
                if (try role.project(allocator, effect, target)) |projected| {
                    try result.appendDistinct(allocator, &index, projected);
                    continue;
                }
                if (role.direct != null or !effect.has_draws) continue;
                const draw = for (effect.ports[result_start..], effect.outputs.items[result_start..]) |port, root| {
                    if (port.kind != .variant_tag) continue;
                    const node = effect.nodes.items[@intFromEnum(root)];
                    if (node == .draw and !node.draw.tail) break node.draw;
                } else continue;
                var column = draw.column;
                var row: usize = 0;
                while (column != .no) : (row += 1) {
                    column = effect.nodes.items[@intFromEnum(column)].column[1];
                    var fixed = try draw.bind(allocator, effect, row);
                    defer fixed.deinit(allocator);
                    if (try role.project(allocator, &fixed, target)) |projected|
                        try result.appendDistinct(allocator, &index, projected);
                }
            }
            return result;
        }

        pub fn dispatch(role: CaptureFrame, allocator: std.mem.Allocator, effects: []const EffectSummary, result_start: usize) !Closure {
            var absent = try role.omitted(allocator, effects, result_start, null);
            defer absent.deinit(allocator);
            var result: Closure = .{};
            errdefer result.deinit(allocator);
            if (absent.effects.items.len == 0) return result;
            try result.effects.ensureTotalCapacity(allocator, effects.len + absent.effects.items.len);
            for (effects) |*effect| result.effects.appendAssumeCapacity(try role.guard(allocator, effect));
            for (absent.effects.items) |*effect| result.effects.appendAssumeCapacity(effect.share());
            return result;
        }

        fn guard(role: CaptureFrame, allocator: std.mem.Allocator, effect: *const EffectSummary) !EffectSummary {
            var builder = try Builder.open(allocator, effect);
            defer builder.deinit(allocator);
            try role.prepend(allocator, &builder, true);
            return builder.freeze(allocator);
        }

        fn prepend(role: CaptureFrame, allocator: std.mem.Allocator, builder: *Builder, present: bool) !void {
            // The guard is evaluated at entry, even before a possible
            // failure. A stale capture still has a storage identity.
            try builder.effect.checks.insert(allocator, 0, .{
                .operand = try builder.intern(allocator, .{ .storage_identity = role.anchor }),
                .other = try builder.intern(allocator, .absent_observation),
                .expected = !present,
                .origin = null,
            });
        }

        // Omit only direct, positive entry demands on this frame. Every
        // surviving root must be independent of it. At dispatch, keep
        // the original port layout. At erasure, use provider coordinates.
        fn project(role: CaptureFrame, allocator: std.mem.Allocator, effect: *const EffectSummary, target: ?[]const Property) !?EffectSummary {
            const map = try allocator.alloc(u32, effect.ports.len);
            defer allocator.free(map);
            for (map, 0..) |*coordinate, i| coordinate.* = @intCast(i);
            for (role.first..role.end) |i| {
                if (!effect.exitPreservesEntry(i)) return null;
                map[i] = discarded_result;
            }
            const producers = try allocator.alloc(u32, if (target) |ports| ports.len else 0);
            defer allocator.free(producers);
            if (target) |ports| {
                const end = role.source(ports.len);
                if (end > map.len) return error.InvalidInterface;
                var regions: Renaming = .{};
                defer regions.deinit(allocator);
                for (producers, ports, 0..) |*from, port, i| {
                    from.* = @intCast(role.source(i));
                    const formal = effect.ports[from.*];
                    if (formal.kind != port.kind or Property.isLexicalRegion(formal.region) != Property.isLexicalRegion(port.region) or
                        !try regions.match(allocator, port.region, formal.region)) return null;
                    map[from.*] = @intCast(i);
                }
                if (role.direct) |id| map[role.anchor] = map[id];
                // A model may reserve backing for another outcome.
                for (end..map.len) |i| {
                    if (!effect.dormantBacking(i)) return null;
                    map[i] = discarded_result;
                }
            }

            var view = effect.*;
            var checks: std.ArrayList(Check) = .empty;
            defer checks.deinit(allocator);
            var entry = true;
            for (effect.checks.items) |check| {
                if (entry) {
                    if (effect.entryDemand(check)) |demand| {
                        if (role.contains(demand[0]) and (demand[1] == null or role.contains(demand[1].?))) continue;
                    } else entry = false;
                }
                try checks.append(allocator, check);
            }
            view.checks = checks;
            var live = view.checkLocalProjection(allocator, effect.ports.len, map, .{}) catch |err| switch (err) {
                error.UninitializedLocalValue, error.UnpublishedStorageIdentity => return null,
                else => return err,
            };
            defer live.deinit(allocator);
            if (target) |ports|
                return try view.composeTerms(allocator, ports, map, null, null, .{ .producers = producers, .framed = &.{} }, live, null);

            std.debug.assert(role.direct == null);
            // A removed precondition cannot supply a known post-value.
            var builder = try Builder.open(allocator, &view);
            defer builder.deinit(allocator);
            for (role.first..role.end) |i|
                builder.effect.outputs.items[i] = try builder.intern(allocator, .{ .input = @intCast(i) });
            try role.prepend(allocator, &builder, false);
            return try builder.freeze(allocator);
        }
    };

    fn dormantBacking(self: *const EffectSummary, index: usize) bool {
        if (!Property.isLexicalRegion(self.ports[index].region)) return false;
        const value = self.nodes.items[@intFromEnum(self.outputs.items[index])];
        return switch (self.ports[index].kind) {
            .generation => value == .fresh,
            .custody => value == .vacant_custody,
            .acquisition_origin => value == .absent_receipt,
            .authority, .read_authority, .occupancy, .backing_valid => value == .constant and !value.constant,
            else => false,
        };
    }

    fn tokenDemand(self: *const EffectSummary, check: Check) ?u32 {
        if (check.use != .predicate or check.origin == null or check.expected) return null;
        const operand = self.nodes.items[@intFromEnum(check.operand)];
        if (operand != .input) return null;
        const empty = self.nodes.items[@intFromEnum(check.other orelse return null)];
        const kind = self.ports[operand.input].kind;
        return if ((empty == .vacant_custody and kind.isCustody()) or (empty == .absent_receipt and kind.isReceipt())) operand.input else null;
    }

    /// An implementation may require fewer entry facts. All remaining
    /// obligations, guards, linear transitions and exits must still agree.
    pub fn refinesContract(self: *const EffectSummary, allocator: std.mem.Allocator, other: *const EffectSummary, granted_writes: []const u32) !bool {
        var actual = self.*;
        var promised = other.*;
        var count: usize = 0;
        for (other.checks.items) |check| {
            if (other.entryDemand(check) == null) break;
            count += 1;
        }
        const available = other.checks.items[0..count];
        promised.checks.items = other.checks.items[count..];
        for (self.checks.items) |check| {
            const demand = self.entryDemand(check) orelse break;
            actual.checks.items = actual.checks.items[1..];
            if (demand[1] == null and self.ports[demand[0]].kind == .authority and
                std.mem.indexOfScalar(u32, granted_writes, demand[0]) != null) continue;
            for (available) |given| {
                // Authorization can survive a lifetime-only loan. It
                // cannot certify an actual memory access through it.
                if (given.use == .authorization and check.use != .authorization) continue;
                if (std.meta.eql(demand, other.entryDemand(given).?)) break;
            } else return false;
        }
        // A direct availability test can be stronger in the contract.
        // Leave it in the public graph and keep all events in order.
        var aligned: std.ArrayList(Check) = .empty;
        defer aligned.deinit(allocator);
        if (promised.checks.items.len > actual.checks.items.len) {
            for (promised.checks.items) |check| {
                if (other.tokenDemand(check)) |token| {
                    if (aligned.items.len >= actual.checks.items.len or
                        self.tokenDemand(actual.checks.items[aligned.items.len]) != token) continue;
                }
                try aligned.append(allocator, check);
            }
            promised.checks.items = aligned.items;
        }
        // Boundary positions have already been matched by their typed
        // roles. Region numbers are graph-local even for formal captures:
        // reducing an unused sibling can leave holes in one numbering.
        // Preserve the alias class and the entire partition of properties.
        if (self.ports.len != other.ports.len) return false;
        var places: Renaming = .{};
        defer places.deinit(allocator);
        var slots: Renaming = .{};
        defer slots.deinit(allocator);
        for (self.ports, other.ports) |left, right| {
            if (left.kind != right.kind) return false;
            if (left.kind == .local_control) {
                if (!try slots.match(allocator, left.region, right.region)) return false;
            } else if (!Property.sameStorageClass(left.region, right.region) or
                !try places.match(allocator, left.region, right.region)) return false;
        }
        promised.ports = self.ports;
        // Reduction can replace an unchanged port with a value known on
        // normal return. Compare that equation under each checked prefix.
        var preserved = try std.DynamicBitSetUnmanaged.initEmpty(allocator, self.ports.len);
        defer preserved.deinit(allocator);
        if (self.has_normal_exit and other.has_normal_exit) {
            for (0..self.ports.len) |i| {
                if (self.exitPreservesEntry(i) and other.exitPreservesEntry(i)) preserved.set(i);
            }
        }
        var fresh: Renaming = .{};
        defer fresh.deinit(allocator);
        return actual.compareRoots(allocator, &promised, false, .{ .private = preserved, .names = &fresh });
    }

    // Common roots impose a partial bijection. Extend it injectively
    // over the remaining roots of the two mutually exclusive outcomes.
    const Renaming = struct {
        right_to_left: std.AutoHashMapUnmanaged(u32, u32) = .empty,
        used: std.AutoHashMapUnmanaged(u32, void) = .empty,

        fn deinit(self: *Renaming, allocator: std.mem.Allocator) void {
            self.right_to_left.deinit(allocator);
            self.used.deinit(allocator);
        }

        fn match(self: *Renaming, allocator: std.mem.Allocator, left: u32, right: u32) !bool {
            const binding = try self.right_to_left.getOrPut(allocator, right);
            if (binding.found_existing) return binding.value_ptr.* == left;
            if ((try self.used.getOrPut(allocator, left)).found_existing) return false;
            binding.value_ptr.* = left;
            return true;
        }

        fn reuse(self: *const Renaming, right: u32, offset: u32) ?u32 {
            if (self.right_to_left.get(right)) |left| return left;
            // An unclaimed local number can stay unchanged on both
            // arms. The term must still match for the choice to fold.
            // Conflicts go into a separate namespace starting at offset.
            if (right < offset and !self.used.contains(right)) return right;
            return null;
        }
    };

    const Occurrence = struct {
        fingerprint: u64,
        bundle: Id,

        fn less(_: void, a: Occurrence, b: Occurrence) bool {
            return a.fingerprint < b.fingerprint;
        }
    };

    // Choose a correspondence without searching permutations. Equal
    // fingerprints retain their relative order. In an ambiguous bucket
    // this can miss an equivalence, but never proves one: all fields and
    // the open tail must still match under the SAME renaming as every
    // visible output and every ordered obligation.
    fn occurrences(self: *const EffectSummary, allocator: std.mem.Allocator, root: Id, members: *std.ArrayList(Occurrence)) !Id {
        var hashes: std.ArrayList(u64) = .empty;
        defer hashes.deinit(allocator);
        try self.hashNodes(allocator, &hashes);
        var tail = root;
        while (self.nodes.items[@intFromEnum(tail)] == .member) {
            const pair = self.nodes.items[@intFromEnum(tail)].member;
            try members.append(allocator, .{ .bundle = pair[0], .fingerprint = hashes.items[@intFromEnum(pair[0])] });
            tail = pair[1];
        }
        std.mem.sort(Occurrence, members.items, {}, Occurrence.less);
        return tail;
    }

    const RootMatch = struct {
        private: std.DynamicBitSetUnmanaged,
        names: *Renaming,
    };

    fn compareRoots(self: *const EffectSummary, allocator: std.mem.Allocator, other: *const EffectSummary, diagnostics: bool, factored: ?RootMatch) !bool {
        if (self.owner != null and self.owner == other.owner) return true;
        if (self.ports.len != other.ports.len or
            self.checks.items.len != other.checks.items.len or
            self.has_normal_exit != other.has_normal_exit or
            self.outputs.items.len != other.outputs.items.len) return false;
        for (self.ports, other.ports) |left, right|
            if (!std.meta.eql(left, right)) return false;

        const Pair = struct { left: Id, right: Id };
        var pending: std.ArrayList(Pair) = .empty;
        defer pending.deinit(allocator);
        var seen: std.AutoHashMapUnmanaged(Pair, void) = .empty;
        defer seen.deinit(allocator);
        for (self.checks.items, other.checks.items) |left, right| {
            if (left.use != right.use or left.expected != right.expected or (left.origin == null) != (right.origin == null) or (diagnostics and left.origin != right.origin) or
                (left.other == null) != (right.other == null)) return false;
            if (left.other) |second_operand| try pending.append(allocator, .{ .left = second_operand, .right = right.other.? });
            try pending.append(allocator, .{ .left = left.operand, .right = right.operand });
        }
        for (self.outputs.items, other.outputs.items, 0..) |left, right, i| {
            if (factored) |match| if (match.private.isSet(i)) continue;
            try pending.append(allocator, .{ .left = left, .right = right });
        }

        var local: Renaming = .{};
        defer local.deinit(allocator);
        const names = if (factored) |group| group.names else &local;
        while (pending.pop()) |pair| {
            // Fresh leaves in equal subgraphs still constrain the
            // renaming used to compare other roots.
            if (self.nodes.items.ptr == other.nodes.items.ptr and
                self.boolean_interface and pair.left == pair.right) continue;
            const entry = try seen.getOrPut(allocator, pair);
            if (entry.found_existing) continue;
            var left = self.nodes.items[@intFromEnum(pair.left)];
            var right = other.nodes.items[@intFromEnum(pair.right)];
            if (std.meta.activeTag(left) != std.meta.activeTag(right)) return false;
            if (left == .product and left.product.kind != right.product.kind) return false;
            if (left == .borrowed and left.borrowed.writable != right.borrowed.writable) return false;
            if (left == .suspended and (left.suspended.until != right.suspended.until or
                left.suspended.lifetime_only != right.suspended.lifetime_only)) return false;
            if (left.identityName()) |name| {
                if (!try names.match(allocator, name.*, right.identityName().?.*)) return false;
            }
            switch (left) {
                .constant => |value| if (value != right.constant) return false,
                .ambient => |permission| if (!std.meta.eql(permission, right.ambient)) return false,
                .vacant_custody, .absent_observation, .absent_receipt => {},
                .input => |port| if (port != right.input) return false,
                .lifetime_root, .interior => |base| try pending.append(allocator, .{ .left = base, .right = right.operands()[0].? }),
                .storage_identity => |port| if (port != right.storage_identity) return false,
                .draw => |d| {
                    if (d.rank != right.draw.rank or d.tail != right.draw.tail) return false;
                    try pending.append(allocator, .{ .left = d.column, .right = right.draw.column });
                },
                .fresh, .fresh_custody => {},
                .fresh_receipt => |receipt| if (receipt.worker != right.fresh_receipt.worker) return false,
                .member => {
                    var lhs: std.ArrayList(Occurrence) = .empty;
                    defer lhs.deinit(allocator);
                    var rhs: std.ArrayList(Occurrence) = .empty;
                    defer rhs.deinit(allocator);
                    const l = try self.occurrences(allocator, pair.left, &lhs);
                    const r = try other.occurrences(allocator, pair.right, &rhs);
                    if (lhs.items.len != rhs.items.len) return false;
                    try pending.append(allocator, .{ .left = l, .right = r });
                    for (lhs.items, rhs.items) |a, b| {
                        if (a.fingerprint != b.fingerprint) return false;
                        try pending.append(allocator, .{ .left = a.bundle, .right = b.bundle });
                    }
                },
                .column, .product, .dependent, .restricted, .borrowed, .projected, .suspended => for (left.operands(), right.operands()) |a, b|
                    try pending.append(allocator, .{ .left = a.?, .right = b.? }),
                .select => |select| {
                    const rhs = right.select;
                    if (predicateKey(self.ports, select) !=
                        predicateKey(other.ports, rhs)) return false;
                    try pending.append(allocator, .{ .left = select.value, .right = rhs.value });
                    try pending.append(allocator, .{ .left = select.fallback, .right = rhs.fallback });
                },
            }
        }
        return true;
    }

    /// Symmetric query on bound storage identities. Equality is always overlap.
    pub const StorageOverlap = struct {
        context: *const anyopaque,
        mayOverlap: *const fn (*const anyopaque, u32, u32) bool,
    };

    fn resolveLeaf(self: *const EffectSummary, id: Id, mapping: []const u32, overlap: ?StorageOverlap) Node {
        return self.resolveLeafWithInput(id, mapping, overlap, null).?;
    }

    fn resolveLeafWithInput(self: *const EffectSummary, id: Id, mapping: []const u32, overlap: ?StorageOverlap, input: anytype) ?Node {
        var current = id;
        while (true) switch (self.nodes.items[@intFromEnum(current)]) {
            .product, .member, .column, .draw => return null,
            .constant, .input, .ambient, .dependent, .restricted, .borrowed, .projected, .suspended, .lifetime_root, .interior, .storage_identity, .fresh, .fresh_receipt, .fresh_custody, .vacant_custody, .absent_observation, .absent_receipt => return self.nodes.items[@intFromEnum(current)],
            .select => |select| {
                if (select.control) {
                    if (@TypeOf(input) == @TypeOf(null)) return null;
                    const selected = readEntry(input, select.read, self.ports[select.read]).boolean;
                    current = if (selected) select.value else select.fallback;
                    continue;
                }
                const left = mapping[select.read];
                const right = mapping[select.write];
                const selected = if (overlap) |relation|
                    select.relation.holds(left == right, relation.context, left, right, relation.mayOverlap)
                else
                    left == right;
                current = if (selected)
                    select.value
                else
                    select.fallback;
            },
        };
    }

    pub const Value = union(enum) {
        boolean: bool,
        // Concrete caller tokens occupy the low bits. Generated tokens carry
        // a separate namespace bit and the invocation and local identity.
        custody: ?u128,
        reference_origin: u32,
        // The scalar execution oracle cannot name an unresolved position.
        // This is output-only and cannot be supplied as an entry fact.
        unresolved_position,
        lifetime_root: u32,
        absent_observation,
        absent_receipt,
        generation: struct { invocation: u64, name: u64 },
        acquisition_receipt: Receipt,

        const Receipt = struct { invocation: u64, name: u64, worker: ?FunctionId = null };
    };

    fn readEntry(input: anytype, port: u32, property: Property) Value {
        if (@typeInfo(@TypeOf(input)) == .@"struct") return input.load(property);
        return if (@TypeOf(input[port]) == bool) .{ .boolean = input[port] } else input[port];
    }

    fn valueAt(self: *const EffectSummary, id: Id, mapping: []const u32, input: anytype, invocation: u64, overlap: ?StorageOverlap) Value {
        return switch (self.resolveLeafWithInput(id, mapping, overlap, input).?) {
            .constant => |value| .{ .boolean = value },
            // Parameter coordinates and module binding IDs have separate
            // namespaces. A plain argument vector grants no ambient access.
            .ambient => |permission| .{ .boolean = if (@typeInfo(@TypeOf(input)) == .@"struct" and @hasDecl(@TypeOf(input), "allowsModule"))
                input.allowsModule(permission)
            else
                false },
            .vacant_custody => .{ .custody = null },
            .absent_observation => .absent_observation,
            .absent_receipt => .absent_receipt,
            .interior, .dependent, .restricted, .borrowed, .projected => .unresolved_position,
            .suspended => .{ .boolean = false },
            .input => |port| readEntry(input, port, self.ports[port]),
            .lifetime_root => |base| switch (self.resolveLeafWithInput(base, mapping, overlap, input).?) {
                .storage_identity => |port| .{ .lifetime_root = mapping[port] },
                else => .unresolved_position,
            },
            .storage_identity => |port| .{ .reference_origin = mapping[port] },
            .fresh => |name| .{ .generation = .{ .invocation = invocation, .name = name } },
            .fresh_receipt => |receipt| .{ .acquisition_receipt = .{ .invocation = invocation, .name = receipt.name, .worker = receipt.worker } },
            .fresh_custody => |name| .{ .custody = (@as(u128, 1) << 127) | (@as(u128, invocation) << 32) | name },
            .product, .member, .select, .column, .draw => unreachable,
        };
    }

    fn evaluate(self: *const EffectSummary, id: Id, mapping: []const u32, input: []const bool) bool {
        return self.valueAt(id, mapping, input, 0, null).boolean;
    }

    pub fn apply(self: *const EffectSummary, mapping: []const u32, input: []const bool, output: []bool) ?DiagnosticId {
        return self.applyValues(mapping, input, output, 0);
    }

    // All properties of one formal region use the same mapping.
    // Aliased inputs of the same kind agree. For a typed invocation,
    // the caller supplies a namespace unused by all entry generations.
    fn applyValues(self: *const EffectSummary, mapping: []const u32, input: anytype, output: anytype, invocation: u64) ?DiagnosticId {
        return switch (self.execute(mapping, input, output, invocation)) {
            .normal => null,
            .failure => |origin| origin,
            .disabled => unreachable,
        };
    }

    pub const Outcome = union(enum) { normal, disabled, failure: DiagnosticId };

    /// Concrete oracle for one fixed outcome. A column has no preferred
    /// representative. Bind its rows before requesting a single result.
    pub fn executeChecked(self: *const EffectSummary, allocator: std.mem.Allocator, mapping: []const u32, input: []const Value, output: []Value, invocation: u64) !Outcome {
        return self.executeCheckedWithOverlap(allocator, mapping, input, output, invocation, null);
    }

    /// Bind exact places before application. Equal places share a cell
    /// even when the caller supplied distinct coordinates for them.
    pub fn executeAtPlaces(self: *const EffectSummary, allocator: std.mem.Allocator, mapping: []const u32, input: []const Value, output: []Value, invocation: u64, storage: *const @import("access_bounds.zig").BoundStorage) !Outcome {
        if (mapping.len != self.ports.len) return error.InvalidInterface;
        const Place = @import("place.zig").PlaceFor(@import("../global/graph.zig").GlobalBindingId);
        const Context = struct {
            pub fn hash(_: @This(), place: Place) u64 {
                var state = std.hash.Wyhash.init(0);
                std.hash.autoHash(&state, place.root);
                for (place.projections) |projection| std.hash.autoHash(&state, projection);
                return state.final();
            }
            pub fn eql(_: @This(), left: Place, right: Place) bool {
                return left.eql(right);
            }
        };
        var coordinates: std.HashMapUnmanaged(Place, u32, Context, std.hash_map.default_max_load_percentage) = .empty;
        defer coordinates.deinit(allocator);
        const canonical = try allocator.alloc(u32, mapping.len);
        defer allocator.free(canonical);
        for (self.ports, mapping, canonical) |property, region, *slot| {
            if (region >= storage.places.len) return error.InvalidInterface;
            slot.* = region;
            if (property.kind.isControl()) continue;
            const place = storage.places[region];
            for (place.projections) |projection| {
                if (projection == .dynamic_index or projection == .dereference) return error.InvalidInterface;
            }
            const entry = try coordinates.getOrPut(allocator, place);
            if (!entry.found_existing) entry.value_ptr.* = region;
            slot.* = entry.value_ptr.*;
        }
        return self.executeCheckedWithOverlap(allocator, canonical, input, output, invocation, .{
            .context = storage,
            .mayOverlap = @import("access_bounds.zig").BoundStorage.mayOverlap,
        });
    }

    pub fn executeCheckedWithOverlap(self: *const EffectSummary, allocator: std.mem.Allocator, mapping: []const u32, input: []const Value, output: []Value, invocation: u64, overlap: ?StorageOverlap) !Outcome {
        if (self.has_draws) return error.UnresolvedSelection;
        if (mapping.len != self.ports.len or input.len != self.ports.len or output.len != self.ports.len)
            return error.InvalidInterface;

        var bindings: std.AutoHashMapUnmanaged(u32, u32) = .empty;
        defer bindings.deinit(allocator);
        var storage: std.AutoHashMapUnmanaged(Property, Value) = .empty;
        defer storage.deinit(allocator);
        var receipts: std.AutoHashMapUnmanaged(Value.Receipt, void) = .empty;
        defer receipts.deinit(allocator);
        var lexical_regions: std.AutoHashMapUnmanaged(u32, void) = .empty;
        defer lexical_regions.deinit(allocator);
        for (self.ports, mapping, input) |formal, actual, value| {
            switch (value) {
                .boolean => if (!formal.kind.isBoolean()) return error.InvalidInterface,
                .custody => if (!formal.kind.isCustody()) return error.InvalidInterface,
                .unresolved_position => return error.InvalidInterface,
                .reference_origin, .lifetime_root => if (formal.kind != .reference_origin) return error.InvalidInterface,
                .absent_receipt => if (!formal.kind.isReceiptIdentity()) return error.InvalidInterface,
                .absent_observation => if (formal.kind != .reference_origin and formal.kind != .generation_snapshot) return error.InvalidInterface,
                .generation => if (!formal.kind.isGeneration()) return error.InvalidInterface,
                .acquisition_receipt => if (!formal.kind.isReceiptIdentity()) return error.InvalidInterface,
            }
            if (formal.kind == .reference_origin and Property.isLexicalRegion(formal.region)) {
                const origin = try lexical_regions.getOrPut(allocator, actual);
                if (origin.found_existing) return error.InvalidInterface;
            }
            if (value == .generation and value.generation.invocation == invocation) return error.InvalidInterface;
            if (value == .acquisition_receipt) {
                const receipt = value.acquisition_receipt;
                if (receipt.invocation == invocation) return error.InvalidInterface;
                if (formal.kind.isReceipt()) {
                    const entry = try receipts.getOrPut(allocator, receipt);
                    if (entry.found_existing) return error.ConflictingReceiptBindings;
                }
            }
            if (!formal.kind.isControl() and !formal.kind.isReceipt()) {
                const binding = try bindings.getOrPut(allocator, formal.region);
                if (binding.found_existing and binding.value_ptr.* != actual) return error.InvalidInterface;
                binding.value_ptr.* = actual;
            }

            // Observations retain independent values while still naming
            // the same referent as the other properties of their formal.
            const kind = formal.storageKind() orelse continue;
            const cell = try storage.getOrPut(allocator, .{ .region = actual, .kind = kind });
            if (cell.found_existing and !std.meta.eql(cell.value_ptr.*, value)) return error.InvalidInterface;
            cell.value_ptr.* = value;
        }
        // Capture the entry before any caller-visible output is written.
        const snapshot = try allocator.dupe(Value, input);
        defer allocator.free(snapshot);
        return self.executeWithOverlap(mapping, snapshot, output, invocation, overlap);
    }

    pub fn execute(self: *const EffectSummary, mapping: []const u32, input: anytype, output: anytype, invocation: u64) Outcome {
        return self.executeWithOverlap(mapping, input, output, invocation, null);
    }

    /// Evaluate only the obligations. A storage-backed reader supplies values
    /// on demand through load(Property); an indexed vector also works.
    pub fn checkEntry(self: *const EffectSummary, mapping: []const u32, input: anytype, invocation: u64, overlap: ?StorageOverlap) Outcome {
        std.debug.assert(mapping.len == self.ports.len);
        for (self.checks.items) |check| {
            // Scalar evaluation has no binding for an open multiset.
            // Production calls must have discharged all such equations.
            std.debug.assert(check.use != .supply);
            if (check.use.suspension() != null or check.use == .invalidate) continue;
            if (check.use == .unloaned or check.use == .holds_copy or check.use == .holds_execution) {
                const grant = self.resolveLeafWithInput(check.operand, mapping, overlap, input).?;
                if (check.use == .unloaned and grant != .suspended) continue;
                if (check.use != .unloaned and grant == .suspended and !grant.suspended.lifetime_only and
                    (check.use == .holds_copy) == (grant.suspended.until == .copied) and
                    std.meta.eql(self.valueAt(grant.suspended.parts[1], mapping, input, invocation, overlap), self.valueAt(check.other.?, mapping, input, invocation, overlap))) continue;
                return if (check.origin) |origin| .{ .failure = origin } else .disabled;
            }
            if (self.has_draws) {
                const left = self.nodes.items[@intFromEnum(check.operand)];
                const right = self.nodes.items[@intFromEnum(check.other orelse .no)];
                if (left == .draw or right == .draw) {
                    const draw = if (left == .draw) left.draw else right.draw;
                    var rows = draw.zip(self.nodes.items, .{ check.operand, check.other orelse .no }).?;
                    while (rows.next() catch unreachable) |row| {
                        const value = self.valueAt(row[0], mapping, input, invocation, overlap);
                        const holds = if (check.other != null)
                            std.meta.eql(value, self.valueAt(row[1], mapping, input, invocation, overlap))
                        else
                            value.boolean;
                        if (holds != check.expected) return .{ .failure = check.origin.? };
                    }
                    continue;
                }
            }
            const operand = self.valueAt(check.operand, mapping, input, invocation, overlap);
            if (check.use == .match_if_present and operand == .absent_observation) continue;
            const passed = if (check.other) |other|
                std.meta.eql(operand, self.valueAt(other, mapping, input, invocation, overlap)) == check.expected
            else
                operand.boolean == check.expected;
            if (!passed) return if (check.origin) |origin| .{ .failure = origin } else .disabled;
        }
        return if (self.has_normal_exit) .normal else .disabled;
    }

    pub fn exitStorageCoordinate(self: *const EffectSummary, port: usize) ?u32 {
        if (!self.has_normal_exit) return null;
        const node = self.nodes.items[@intFromEnum(self.outputs.items[port])];
        return if (node == .storage_identity) node.storage_identity else null;
    }

    pub fn exitEntryCoordinate(self: *const EffectSummary, port: usize) ?u32 {
        if (!self.has_normal_exit) return null;
        const node = self.nodes.items[@intFromEnum(self.outputs.items[port])];
        return if (node == .input) node.input else null;
    }

    pub fn exitProvesFreshCustody(self: *const EffectSummary, allocator: std.mem.Allocator, port: usize, active: ?usize) !bool {
        return try self.exitImplies(allocator, active, port, .fresh_custody) != false;
    }

    pub fn exitProvesVacantCustody(self: *const EffectSummary, allocator: std.mem.Allocator, port: usize, active: ?usize) !bool {
        return try self.exitImplies(allocator, active, port, .vacant_custody) != false;
    }

    /// A returned acquisition has to originate in this invocation. An
    /// incoming receipt or an execution witness cannot prove this role.
    pub fn exitProvesAcquisition(self: *const EffectSummary, allocator: std.mem.Allocator, port: usize, active: ?usize, issued: bool) !bool {
        if (self.ports[port].kind != .acquisition_receipt) return error.InvalidInterface;
        return try self.exitImplies(allocator, active, port, .{ .acquisition = issued }) != false;
    }

    /// null means no reachable obligation. A live backing must be named
    /// by the returned observation under the same control and alias choices.
    pub fn exitExposesBacking(self: *const EffectSummary, allocator: std.mem.Allocator, custody: usize, observation: usize) !?bool {
        return self.exitImplies(allocator, custody, observation, .{ .backing = self.ports[custody].region });
    }

    /// Classify entry provenance under the same guard as the other
    /// postconditions. A conditional second copy cannot count as absence.
    pub fn exitEntryRelation(self: *const EffectSummary, allocator: std.mem.Allocator, port: usize, active: ?usize, input: usize) !enum { unreachable_exit, always, never, mixed } {
        const exact = try self.exitImplies(allocator, active, port, .{ .entry = .{ .index = input, .matches = true } }) orelse return .unreachable_exit;
        if (exact) return .always;
        if (try self.exitImplies(allocator, active, port, .{ .entry = .{ .index = input, .matches = false } }) == true) return .never;
        return .mixed;
    }

    const TermPredicate = union(enum) {
        entry: struct { index: usize, matches: bool },
        fresh_custody,
        vacant_custody,
        local_custody,
        acquisition: bool,
        backing: u32,
        permitted_sources: []const bool,
    };

    pub fn exitUsesOnly(self: *const EffectSummary, allocator: std.mem.Allocator, port: usize, active: ?usize, permitted: []const bool) !bool {
        if (permitted.len != self.ports.len) return error.InvalidInterface;
        return try self.exitImplies(allocator, active, port, .{ .permitted_sources = permitted }) != false;
    }

    /// Consuming the carrier alone establishes no synchronization. The
    /// return must name the same obligation under this outcome's guard.
    pub fn exitReturnsGrant(self: *const EffectSummary, allocator: std.mem.Allocator, active: ?usize, input: usize, suspended: elementary.LoanEnd) !bool {
        if (!self.has_normal_exit) return true;
        if (active) |tag| if (self.exitIsBooleanConstant(tag, false)) return true;
        for (self.checks.items) |root| {
            if (root.use.suspension() != suspended) continue;
            const source: TermPredicate = .{ .entry = .{ .index = input, .matches = true } };
            if (try self.provesTerm(allocator, .{ .exit = active }, root.operand, source) != false) return true;
        }
        return false;
    }

    fn exitImplies(self: *const EffectSummary, allocator: std.mem.Allocator, active: ?usize, output_index: usize, predicate: TermPredicate) !?bool {
        if (!self.has_normal_exit) return null;
        return self.provesTerm(allocator, .{ .exit = active }, self.outputs.items[output_index], predicate);
    }

    // At an operation only earlier checks can constrain the selected
    // value. A published postcondition can instead use an output guard.
    const ProofContext = union(enum) { prefix: *const Builder, exit: ?usize };

    fn provesTerm(self: *const EffectSummary, allocator: std.mem.Allocator, context: ProofContext, consequence: Id, predicate: TermPredicate) !?bool {
        const active = if (context == .exit) context.exit else null;
        const guarded_by_custody = if (active) |port| self.ports[port].kind.isCustody() else false;
        const condition: Id = if (active) |tag| self.outputs.items[tag] else .yes;
        var reachable = false;
        const Pair = struct { value: Id, guard: Id };
        var pending: std.ArrayList(Pair) = .empty;
        defer pending.deinit(allocator);
        var visited: std.AutoHashMapUnmanaged(Pair, void) = .empty;
        defer visited.deinit(allocator);
        try pending.append(allocator, .{
            .value = consequence,
            .guard = condition,
        });
        while (pending.pop()) |next| {
            var pair = next;
            if (context == .prefix) pair.value = context.prefix.followKnownDecision(pair.value);
            if (predicate == .backing) pair.value = self.storageTarget(pair.value, .identity);
            const value = self.nodes.items[@intFromEnum(pair.value)];
            const guard = self.nodes.items[@intFromEnum(pair.guard)];
            if (if (guarded_by_custody) guard == .vacant_custody else pair.guard == .no) continue;
            // Compare every possible return, pairing a conditional
            // obligation with the corresponding value of the same row.
            if (guard == .draw or value == .draw) {
                if ((try visited.getOrPut(allocator, pair)).found_existing) continue;
                const draw = if (guard == .draw) guard.draw else value.draw;
                var rows = draw.zip(self.nodes.items, .{ pair.value, pair.guard }) orelse return false;
                while (try rows.next()) |row|
                    try pending.append(allocator, .{ .value = row[0], .guard = row[1] });
                continue;
            }
            if (guard != .select) reachable = true;
            const proven = switch (predicate) {
                .entry => |input| (value == .input and value.input == input.index) == input.matches,
                .backing => |region| value == .storage_identity and self.ports[value.storage_identity].region == region,
                .fresh_custody => value == .fresh_custody,
                .local_custody => value == .fresh_custody or value == .vacant_custody,
                .vacant_custody => value == .vacant_custody,
                .acquisition => |issued| if (issued) value == .fresh_receipt and value.fresh_receipt.worker == null else value == .absent_receipt,
                .permitted_sources => |allowed| switch (value) {
                    .input, .storage_identity => |port| allowed[port],
                    .absent_observation, .fresh => true,
                    else => false,
                },
            };
            if (proven and guard != .select and value != .select) continue;
            const entry = try visited.getOrPut(allocator, pair);
            if (entry.found_existing) continue;
            // Observation constructors retain every dependency under the
            // same outcome guard. A decision selects one branch instead.
            if (predicate == .permitted_sources and value != .select and value.operands()[0] != null) {
                for (value.operands()) |child| {
                    try pending.append(allocator, .{ .value = child orelse continue, .guard = pair.guard });
                }
                continue;
            }
            if (value != .select) {
                if (guard != .select) return false;
                try pending.appendSlice(allocator, &.{
                    .{ .value = pair.value, .guard = guard.select.value },
                    .{ .value = pair.value, .guard = guard.select.fallback },
                });
                continue;
            }
            const aligned = guard == .select and predicateKey(self.ports, guard.select) == predicateKey(self.ports, value.select);
            try pending.appendSlice(allocator, &.{
                .{ .value = value.select.value, .guard = if (aligned) guard.select.value else pair.guard },
                .{ .value = value.select.fallback, .guard = if (aligned) guard.select.fallback else pair.guard },
            });
        }
        return if (reachable) true else null;
    }

    // A write already updates every alias when instantiated. The shadow
    // output contributes no independent effect if the writer survives.
    // Checks and reads of the shadow remain ordinary graph roots.
    const Reflections = struct {
        nodes: []const Node,
        current: Id,

        fn next(self: *Reflections) ?u32 {
            const node = self.nodes[@intFromEnum(self.current)];
            if (node != .select) return null;
            self.current = node.select.fallback;
            return node.select.write;
        }
    };

    // A normal exit is reached only after all of its checks. Restrict
    // this proof to unconditional tests of the exact pair. It must not
    // be used to simplify any earlier obligation.
    fn distinctOnReturn(self: *const EffectSummary, a: usize, b: usize) bool {
        const pair = aliasKey(self.ports[a].region, self.ports[b].region);
        for (self.checks.items) |check| {
            if (check.use != .predicate or check.other != null) continue;
            const node = self.nodes.items[@intFromEnum(check.operand)];
            if (node != .select or node.select.control) continue;
            const edge = node.select;
            if (edge.value != (if (check.expected) Id.no else Id.yes)) continue;
            if (aliasKey(aliasRegion(self.ports, edge.read), aliasRegion(self.ports, edge.write)) == pair) return true;
        }
        return false;
    }

    // On a hit, reader and writer name one place. Both the value
    // observed at the write and the writer's final version may still
    // contain tests that have already missed on this path. Restrict
    // both roots to the same facts, without changing either graph.
    fn onAliasHit(self: *const EffectSummary, reader: usize, hit: Id, term: Id) Id {
        const writer = self.nodes.items[@intFromEnum(hit)].select.write;
        var prior = self.outputs.items[reader];
        var value = term;
        while (true) {
            const node = self.nodes.items[@intFromEnum(value)];
            if (node != .select) return value;
            const edge = node.select;
            if (edge.control or edge.relation != .identity or edge.read != writer or edge.write >= self.ports.len) return value;
            if (!self.distinctOnReturn(reader, edge.write)) {
                while (prior != hit) {
                    const missed = self.nodes.items[@intFromEnum(prior)].select;
                    prior = missed.fallback;
                    if (missed.write == edge.write) break;
                } else return value;
            }
            value = edge.fallback;
        }
    }

    // An untouched port can reflect several writes. Each hit must yield
    // the producer's final value and the all-miss path must frame the port.
    // Validate the entire chain before allowing any consumer to omit it.
    fn reflections(self: *const EffectSummary, port: usize) ?Reflections {
        if (!self.has_normal_exit or self.ports[port].storageKind() == null) return null;
        const root = self.outputs.items[port];
        var id = root;
        var node = self.nodes.items[@intFromEnum(root)];
        if (node != .select) return null;
        while (node == .select) {
            const edge = node.select;
            if (edge.control or edge.relation != .identity or edge.read != port or edge.write == port or
                !self.ports[edge.write].sharesFrontier(self.ports[port])) return null;
            // The all-miss path has already excluded every earlier
            // producer in the chain, including prior writes through
            // this same position. Their hit values are unreachable.
            const active = id;
            var seen = root;
            while (seen != id) {
                const earlier = self.nodes.items[@intFromEnum(seen)].select;
                if (earlier.write == edge.write) break;
                seen = earlier.fallback;
            }
            id = edge.fallback;
            node = self.nodes.items[@intFromEnum(id)];
            if (seen != active) continue;
            const final = self.outputs.items[edge.write];
            if (final != edge.value and self.onAliasHit(port, active, final) != self.onAliasHit(port, active, edge.value))
                return null;
        }
        if (node != .input or node.input != port) return null;
        return .{ .nodes = self.nodes.items, .current = root };
    }

    pub fn reflectsWrites(self: *const EffectSummary, port: usize) bool {
        return self.reflections(port) != null;
    }

    /// Conformance checks every input producer separately. A private
    /// result or backing port is outside that proof.
    pub fn reflectsInputWrites(self: *const EffectSummary, port: usize, input_count: usize) bool {
        var writes = self.reflections(port) orelse return false;
        while (writes.next()) |producer| if (producer >= input_count) return false;
        return true;
    }

    fn framedBySelection(self: *const EffectSummary, port: usize, binding: []const u32) bool {
        if (self.exitForwardsEntry(port)) return true;
        var writes = self.reflections(port) orelse return false;
        while (writes.next()) |producer| {
            if (binding[producer] == discarded_result) return false;
        }
        return true;
    }

    pub fn exitForwardsEntry(self: *const EffectSummary, port: usize) bool {
        return (self.exitEntryCoordinate(port) orelse return false) == port;
    }

    pub fn exitPreservesEntryIdentity(self: *const EffectSummary, port: usize) bool {
        const coordinate = self.exitEntryCoordinate(port) orelse return false;
        if (coordinate == port) return true;
        for (self.checks.items) |check| {
            const other = check.other orelse continue;
            const left = self.nodes.items[@intFromEnum(check.operand)];
            const right = self.nodes.items[@intFromEnum(other)];
            if (check.use != .predicate or !check.expected or left != .input or right != .input) continue;
            if ((left.input == port and right.input == coordinate) or
                (right.input == port and left.input == coordinate)) return true;
        }
        return false;
    }

    pub fn exitPreservesEntry(self: *const EffectSummary, port: usize) bool {
        if (self.exitPreservesEntryIdentity(port)) return true;
        if (!self.has_normal_exit or !self.ports[port].kind.isBoolean()) return false;
        const output = self.outputs.items[port];
        if (output != .yes and output != .no) return false;
        return self.entryRequires(port, output == .yes);
    }

    /// A readonly view may withhold the storage grant without exercising
    /// it. Verify the dependency, including terminal alternatives, before
    /// binding that input to the caller's actual grant.
    pub fn onlySuspendsWrite(self: *const EffectSummary, allocator: std.mem.Allocator, port: usize) !bool {
        return self.preservesGrant(allocator, port, .readonly);
    }

    fn preservesGrant(self: *const EffectSummary, allocator: std.mem.Allocator, port: usize, purpose: enum { readonly, lifetime }) !bool {
        for (self.checks.items) |check| {
            if (purpose == .lifetime and check.use == .authorization) continue;
            if (try self.selectsGrant(allocator, check.operand, @intCast(port))) return false;
            if (check.other) |second| if (try self.selectsGrant(allocator, second, @intCast(port))) return false;
        }
        if (!self.has_normal_exit) return true;
        if (purpose == .lifetime and self.reflectsWrites(port)) return true;
        var id = self.outputs.items[port];
        while (true) switch (self.nodes.items[@intFromEnum(id)]) {
            .input => |coordinate| return coordinate == port,
            .suspended => |held| id = held.parts[0],
            else => return false,
        };
    }

    pub fn requiresWrite(self: *const EffectSummary, region: u32) bool {
        for (self.ports, 0..) |property, i| {
            if (property.region == region and property.kind == .authority) return self.entryRequires(i, true);
        }
        return false;
    }

    // A branch assumption can restrict a path, but cannot demand a
    // value or turn a missing one into a diagnostic.
    fn requiredValue(self: *const EffectSummary, check: Check) ?u32 {
        if (check.use != .predicate or check.origin == null or !check.expected or check.other != null) return null;
        const operand = self.nodes.items[@intFromEnum(check.operand)];
        if (operand != .input or self.ports[operand.input].kind != .value_occupied) return null;
        return operand.input;
    }

    fn requiresEmpty(self: *const EffectSummary, port: usize) bool {
        for (self.checks.items) |check| {
            if (check.use != .exhausted) continue;
            const node = self.nodes.items[@intFromEnum(check.operand)];
            if (node == .input and node.input == port) return true;
        }
        return false;
    }

    pub fn requiresValue(self: *const EffectSummary, port: usize) bool {
        for (self.checks.items) |check| {
            if ((self.requiredValue(check) orelse continue) == port) return true;
        }
        return false;
    }

    fn entryRequires(self: *const EffectSummary, port: usize, value: bool) bool {
        for (self.checks.items) |check| {
            const operand = self.nodes.items[@intFromEnum(check.operand)];
            if ((check.use == .predicate or check.use == .authorization) and check.other == null and
                check.expected == value and operand == .input and operand.input == port) return true;
        }
        return false;
    }

    pub fn vacatesOwner(self: *const EffectSummary, region: u32) bool {
        if (!self.has_normal_exit) return false;
        var empty = false;
        var vacant = false;
        var renewed = false;
        for (self.ports, self.outputs.items) |property, output| {
            if (property.region != region) continue;
            switch (property.kind) {
                .occupancy => empty = output == .no,
                .custody => vacant = self.nodes.items[@intFromEnum(output)] == .vacant_custody,
                .generation => renewed = self.nodes.items[@intFromEnum(output)] == .fresh,
                else => {},
            }
        }
        return empty and vacant and renewed;
    }

    // Stored observations are components of the moving value. Both the
    // slot and its owner must use the same evaluated selection. The
    // return proof checks every path against the source layout.
    fn carriedObservation(self: *const EffectSummary, origins: []const ?Selection, port: usize) bool {
        const kind = self.ports[port].kind;
        if (kind != .reference_origin and kind != .generation_snapshot) return false;
        const path = origins[port] orelse return false;
        if (path.through != null or path.member == null or path.member.?.next != null) return false;
        for (origins, 0..) |maybe, i| {
            const owner = maybe orelse continue;
            const input = self.ports[i];
            if (input.kind != .custody or owner.member != null or owner.through != null or
                !std.meta.eql(owner.origin, path.origin)) continue;
            if (self.vacatesOwner(input.region) or self.receivesCustody(i)) return true;
        }
        return false;
    }

    fn validateSelections(self: *const EffectSummary, origins: []const ?Selection, mapping: []const u32, framed: bool) !void {
        var unresolved_member = false;
        for (origins, mapping, 0..) |maybe, coordinate, i| {
            const path = maybe orelse continue;
            if (coordinate != symbolic_storage) continue;
            const unchanged = self.exitPreservesEntry(i) or self.reflectsWrites(i);
            if (path.member != null or path.through != null) {
                if (framed and self.carriedObservation(origins, i)) continue;
                if (!unchanged) return error.UnsupportedProjection;
                unresolved_member = true;
            } else if (!unchanged and !self.acceptsSelectedExit(i, self.outputs.items[i], self.nodes.items))
                return error.UnsupportedBody;
        }
        // Unresolved members can be read under their guards. Updating
        // their carrier requires the complete transfer proof above.
        if (unresolved_member) for (self.ports[0..mapping.len], 0..) |property, i| {
            if ((property.kind.isCustody() or property.kind == .value_generation or property.kind == .generation) and
                !self.exitPreservesEntry(i)) return error.UnsupportedProjection;
        };
    }

    fn acceptsSelectedExit(self: *const EffectSummary, port: usize, output: Id, nodes: []const Node) bool {
        return switch (self.ports[port].kind) {
            .occupancy => output == .yes or self.vacatesOwner(self.ports[port].region),
            .generation => nodes[@intFromEnum(output)] == .fresh,
            .backing_valid, .authority, .read_authority => output == .no,
            .custody => nodes[@intFromEnum(output)] == .vacant_custody or self.receivesCustody(port),
            else => false,
        };
    }

    // A selected installation can forward an entry token only if the
    // old place vacates it and the destination proved vacancy. Keep the
    // separation obligation on the call, including non-returning paths.
    fn receivesCustody(self: *const EffectSummary, port: usize) bool {
        const source = self.exitEntryCoordinate(port) orelse return false;
        if (self.ports[source].kind != .custody or !self.vacatesOwner(self.ports[source].region) or
            !self.distinctOnReturn(source, port)) return false;
        for (self.checks.items) |check| {
            const other = check.other orelse continue;
            const operand = self.nodes.items[@intFromEnum(check.operand)];
            if (check.use == .predicate and check.expected and operand == .input and operand.input == port and
                self.nodes.items[@intFromEnum(other)] == .vacant_custody) return true;
        }
        return false;
    }

    fn exitObservesGeneration(self: *const EffectSummary, generation: usize, snapshot: usize) bool {
        const output = self.outputs.items[generation];
        if (output != self.outputs.items[snapshot]) return false;
        const version = self.nodes.items[@intFromEnum(output)];
        // Initializing a vacant position can use its existing generation.
        // Refresh only the supplied view, never another saved observation.
        if (version == .fresh) return true;
        if (version != .input or version.input != generation) return false;
        for (self.ports, 0..) |property, i| {
            if (property.region == self.ports[generation].region and property.kind == .occupancy)
                return self.entryRequires(i, false) and self.exitIsBooleanConstant(i, true);
        }
        return false;
    }

    pub fn exitPreservesEntryControl(self: *const EffectSummary, output: usize, input: usize) bool {
        if (self.exitEntryCoordinate(output)) |entry| return entry == input;
        if (!self.has_normal_exit or !self.ports[input].kind.isControl()) return false;
        const value = switch (self.outputs.items[output]) {
            Id.yes => true,
            Id.no => false,
            else => return false,
        };
        for (self.checks.items) |check| {
            if (check.origin != null or check.other != null or check.expected != value) continue;
            const operand = self.nodes.items[@intFromEnum(check.operand)];
            if (operand == .input and operand.input == input) return true;
        }
        return false;
    }

    /// Only a selected grant can authorize a use. A suspended grant
    /// keeps its predecessor for recovery, but cannot exercise it.
    fn selectsGrant(self: *const EffectSummary, allocator: std.mem.Allocator, output: Id, entry: ?u32) !bool {
        const node = self.nodes.items[@intFromEnum(output)];
        if (node != .select) return if (entry) |port| node == .input and node.input == port else node == .suspended;
        var pending: std.ArrayList(Id) = .empty;
        defer pending.deinit(allocator);
        try pending.append(allocator, output);
        var visited = try std.DynamicBitSetUnmanaged.initEmpty(allocator, self.nodes.items.len);
        defer visited.deinit(allocator);
        while (pending.pop()) |id| {
            const index = @intFromEnum(id);
            if (visited.isSet(index)) continue;
            visited.set(index);
            switch (self.nodes.items[index]) {
                .select => |choice| try pending.appendSlice(allocator, &.{ choice.value, choice.fallback }),
                .suspended => if (entry == null) return true,
                .input => |port| if (entry == port) return true,
                else => {},
            }
        }
        return false;
    }

    fn outstandingDisposition(self: *const EffectSummary, port: usize) ?error{
        OutstandingCustody,
        OutstandingAcquisitionReceipt,
        OutstandingExecution,
    } {
        return switch (self.ports[port].kind) {
            .custody, .value_custody => if (self.nodes.items[@intFromEnum(self.outputs.items[port])] == .vacant_custody)
                null
            else
                error.OutstandingCustody,
            .remainder => if (self.outputs.items[port] == .no) null else error.OutstandingCustody,
            .execution_receipt => if (self.exitHasNoReceipt(port)) null else error.OutstandingExecution,
            .acquisition_receipt => if (self.exitHasNoReceipt(port)) null else error.OutstandingAcquisitionReceipt,
            else => null,
        };
    }

    pub fn exitHasNoReceipt(self: *const EffectSummary, port: usize) bool {
        return self.has_normal_exit and self.ports[port].kind.isReceiptIdentity() and
            self.nodes.items[@intFromEnum(self.outputs.items[port])] == .absent_receipt;
    }

    pub fn exitIsAbsentObservation(self: *const EffectSummary, port: usize) bool {
        return self.has_normal_exit and self.nodes.items[@intFromEnum(self.outputs.items[port])] == .absent_observation;
    }

    pub fn exitIsBooleanConstant(self: *const EffectSummary, port: usize, value: bool) bool {
        return self.has_normal_exit and self.outputs.items[port] == (if (value) Id.yes else Id.no);
    }

    pub const ExitLeaf = union(enum) {
        entry: Property,
        storage_identity: Property,
        lifetime_root: Property,
        boolean: bool,
        fresh: u32,
        fresh_receipt: FreshReceipt,
        fresh_custody: u32,
        vacant_custody,
        absent_observation,
        absent_receipt,
    };

    /// Partial evaluation over an input binding. A sentinel is never a
    /// place. Different symbolic coordinates are not proof of separation.
    pub const BoundView = struct {
        effect: *const EffectSummary,
        ports: []const Property,
        binding: []const u32,
        origins: []const ?Selection = &.{},

        decisions: *Decisions,
        caller: ?*const EffectSummary = null,
        support: []const SelectionSupport = &.{},
        demand: ?*?Draw.Request = null,

        // The views already use their own coordinates. No fresh offset
        // is needed to retry an exact claim on either side of the call.
        fn distinguish(self: BoundView, draw: Draw, callee: bool) error{ ResolveDraw, UnsupportedProjection } {
            const query = self.demand orelse return error.UnsupportedProjection;
            query.* = .{ .name = draw.name, .rank = draw.rank, .callee = callee };
            return error.ResolveDraw;
        }

        /// A projection asks only about terms it actually reads. Keep one
        /// path through those terms, keyed by caller coordinate so repeated
        /// arguments and separate outputs observe the same decision.
        pub const Decisions = struct {
            pub const Choice = struct { port: u32, yes: bool };

            pub fn excludes(self: *const Decisions, other: []const Choice) bool {
                for (other) |a| for (self.path.items) |b| {
                    if (a.port == b.port and a.yes != b.yes) return true;
                };
                return false;
            }

            // Only available after the obligations have been composed.
            // A failing assignment owes no cleanup delta on return.
            normal: ?*const EffectSummary = null,
            path: std.ArrayList(Choice) = .empty,

            pub fn deinit(self: *Decisions, allocator: std.mem.Allocator) void {
                self.path.deinit(allocator);
            }

            pub fn advance(self: *Decisions) bool {
                while (self.path.pop()) |last| {
                    if (last.yes) continue;
                    self.path.appendAssumeCapacity(.{ .port = last.port, .yes = true });
                    return true;
                }
                return false;
            }

            fn resolve(self: *Decisions, port: u32, allocator: ?std.mem.Allocator) !?bool {
                if (boundControl(port)) |literal| return literal == .yes;
                if (self.normal) |effect| {
                    if (effect.entryRequires(port, true)) return true;
                    if (effect.entryRequires(port, false)) return false;
                }
                for (self.path.items) |choice| if (choice.port == port) return choice.yes;
                // Checks can rule out a path, but must never force a split.
                try self.path.append(allocator orelse return null, .{ .port = port, .yes = false });
                return false;
            }
        };

        // Only ports whose custody changes need incidence information.
        // Store reachable places once per selection, never a set of paths
        // or a product of the independent choices in the call.
        pub const SelectionSupport = struct {
            origin: Property,
            formal_region: u32,
            actual_region: u32,
            root: ?Id,
        };

        pub fn collectOwners(self: BoundView, allocator: std.mem.Allocator, list: *std.ArrayList(SelectionSupport)) !void {
            const caller = self.caller orelse return;
            var queue: std.AutoArrayHashMapUnmanaged(Id, void) = .empty;
            defer queue.deinit(allocator);
            for (self.binding, 0..) |slot, i| {
                const input = self.effect.ports[i];
                if (input.kind != .custody or self.effect.exitPreservesEntry(i) or self.effect.reflectsWrites(i)) continue;
                if (i >= self.origins.len) continue;
                const origin = self.origins[i] orelse continue;
                if (slot != symbolic_storage) {
                    const actual_place = self.actual(i) orelse continue;
                    if (actual_place.kind == .custody and Property.isLexicalRegion(actual_place.region))
                        try list.append(allocator, .{ .origin = origin.origin, .formal_region = input.region, .actual_region = actual_place.region, .root = null });
                    continue;
                }
                if (origin.through != null or origin.member != null) return error.UnsupportedProjection;
                const coordinates = &caller.interface_owner.?.coordinates.?;
                const root = caller.outputs.items[coordinates.get(origin.origin) orelse return error.InvalidInterface];
                queue.clearRetainingCapacity();
                try queue.put(allocator, root, {});
                var n: usize = 0;
                while (n < queue.count()) : (n += 1) {
                    const node = caller.nodes.items[@intFromEnum(queue.keys()[n])];
                    if (node == .select and node.select.control) {
                        try queue.put(allocator, node.select.value, {});
                        try queue.put(allocator, node.select.fallback, {});
                        continue;
                    }
                    if (node == .draw) return self.distinguish(node.draw, false);
                    const region = selectedStorageRegion(caller.ports, coordinates, node) orelse return error.UnsupportedProjection;
                    try list.append(allocator, .{ .origin = origin.origin, .formal_region = input.region, .actual_region = region, .root = root });
                }
            }
        }

        // The caller's decision nodes name entry controls. They govern
        // both the chosen place and any Boolean argument derived from it.
        fn reaching(self: BoundView, root: Id, allocator: ?std.mem.Allocator) !?Node {
            const caller = self.caller.?;
            var id = root;
            while (true) {
                const node = caller.nodes.items[@intFromEnum(id)];
                if (node == .draw and allocator != null) return self.distinguish(node.draw, false);
                if (node != .select) return node;
                const edge = node.select;
                if (!edge.control) return null;
                const yes = try self.decisions.resolve(edge.read, allocator) orelse return null;
                id = if (yes) edge.value else edge.fallback;
            }
        }

        fn component(path: Selection, region: u32, kind: Property.Kind) !Property {
            if (path.member) |member|
                return member.resolve(.{ .region = region, .kind = .generation }, kind) orelse return error.UnsupportedProjection;
            return .{ .region = region, .kind = kind };
        }

        // A query about one output must not branch on an unrelated
        // selection. Filter by physical support before reading a guard.
        fn resolve(self: BoundView, formal: usize, region: ?u32, allocator: ?std.mem.Allocator) !?Property {
            if (self.actual(formal)) |property| return property;
            if (formal >= self.binding.len or self.binding[formal] != symbolic_storage) return null;
            const input = self.effect.ports[formal];
            const caller = self.caller orelse return null;
            const path = self.origins[formal] orelse return null;
            for (self.support) |link| {
                const root = link.root orelse continue;
                if (!std.meta.eql(path.origin, link.origin)) continue;
                if (path.member == null and input.region != link.formal_region) continue;
                if (region) |desired| {
                    if ((try component(path, link.actual_region, input.kind)).region != desired) continue;
                }
                const node = try self.reaching(root, allocator) orelse return null;
                const selected = selectedStorageRegion(caller.ports, &caller.interface_owner.?.coordinates.?, node) orelse return error.InvalidInterface;
                return try component(path, selected, input.kind);
            }
            return null;
        }

        fn actual(self: BoundView, formal: usize) ?Property {
            if (formal >= self.binding.len) return null;
            const port = self.binding[formal];
            return if (port < self.ports.len) self.ports[port] else null;
        }

        // A callee control is the reaching value of the argument. Its
        // slot may since have been assigned a different entry decision.
        fn control(self: BoundView, port: u32, allocator: ?std.mem.Allocator) !?bool {
            if (boundControl(port)) |literal| return literal == .yes;
            const caller = self.caller orelse return self.decisions.resolve(port, allocator);
            const node = try self.reaching(caller.outputs.items[port], allocator) orelse return null;
            return switch (node) {
                .constant => |value| value,
                .input => |index| self.decisions.resolve(index, allocator),
                else => null,
            };
        }

        fn leaf(self: BoundView, root: Id, allocator: ?std.mem.Allocator) !?Node {
            var id = root;
            while (true) {
                const node = self.effect.nodes.items[@intFromEnum(id)];
                if (node == .draw and allocator != null) return self.distinguish(node.draw, true);
                if (node != .select) return node;
                const edge = node.select;
                if (edge.control) {
                    if (edge.read >= self.binding.len) return null;
                    const port = self.binding[edge.read];
                    if (port >= self.ports.len and boundControl(port) == null) return null;
                    const choice = try self.control(port, allocator) orelse return null;
                    id = if (choice) edge.value else edge.fallback;
                    continue;
                }
                const a = try self.resolve(edge.read, null, allocator) orelse return null;
                const b = try self.resolve(edge.write, null, allocator) orelse return null;
                const aliases: AliasFacts = .{};
                const hit = aliases.relation(a.region, b.region, edge.relation) orelse return null;
                id = if (hit) edge.value else edge.fallback;
            }
        }

        pub const Disposition = union(enum) { destruction: usize, result: usize };

        /// A consumed token and a returned one are competing destinations
        /// for the same entry obligation. Resolve both after substitution,
        /// under the guards of the term that actually carries the token.
        pub fn custodyOrigin(self: BoundView, allocator: std.mem.Allocator, use: Disposition) !?Property {
            const root = switch (use) {
                .destruction => |index| blk: {
                    const check = self.effect.checks.items[index];
                    std.debug.assert(check.use == .destroy);
                    break :blk check.operand;
                },
                .result => |port| blk: {
                    std.debug.assert(self.effect.ports[port].kind.isCustody());
                    break :blk self.effect.outputs.items[port];
                },
            };
            // The frame accounts only for tokens from entry. A result
            // made solely of local tokens and vacancies claims none.
            if (use == .result and self.effect.nodes.items[@intFromEnum(root)] == .draw and
                try self.effect.provesTerm(allocator, .{ .exit = null }, root, .local_custody) == true) return null;
            return switch (try self.leaf(root, allocator) orelse return error.UnsupportedProjection) {
                .input => |formal| blk: {
                    const actual_port = try self.resolve(formal, null, allocator) orelse return error.UnsupportedProjection;
                    if (!actual_port.kind.isCustody()) return error.InvalidInterface;
                    break :blk actual_port;
                },
                .fresh_custody => null,
                .vacant_custody => if (use == .result) null else error.UnsupportedProjection,
                else => error.UnsupportedProjection,
            };
        }

        pub fn requiresVacantCustody(self: BoundView, region: u32) !bool {
            for (self.effect.checks.items) |check| {
                if (!check.expected) continue;
                const rhs = check.other orelse continue;
                if (self.effect.nodes.items[@intFromEnum(rhs)] != .vacant_custody) continue;
                const term = try self.leaf(check.operand, null) orelse continue;
                if (term != .input) continue;
                const property = try self.resolve(term.input, region, null) orelse continue;
                if (property.kind == .custody and property.region == region) return true;
            }
            return false;
        }

        fn required(self: BoundView, property: Property, expected: bool) bool {
            for (self.binding, 0..) |_, formal| {
                const actual_property = self.actual(formal) orelse continue;
                if (std.meta.eql(actual_property, property) and self.effect.ports[formal].kind == property.kind and
                    self.effect.entryRequires(formal, expected)) return true;
            }
            return false;
        }

        // Substitution can expose the entry value under an alias
        // decision. A constant is a frame only with a matching premise.
        fn retains(self: BoundView, formal: usize, property: Property, value: ExitLeaf) bool {
            return switch (value) {
                .entry => |input| std.meta.eql(input, property),
                .boolean => |bit| self.effect.entryRequires(formal, bit),
                else => false,
            };
        }

        /// Decide framing with the same alias rules as the linear proof,
        /// without splitting on an unresolved condition. Two different
        /// symbolic ports need not denote different storage.
        pub fn preservesEntry(self: BoundView, formal: usize) !bool {
            if (!self.effect.has_normal_exit) return false;
            const property = self.actual(formal) orelse return false;
            if (self.effect.exitPreservesEntryIdentity(formal)) return true;
            const value = try self.exit(null, formal) orelse return false;
            return self.retains(formal, property, value);
        }

        /// Query the post-value of a caller position. An untouched input
        /// keeps its own value. Multiple writers must agree after binding.
        pub fn post(self: BoundView, allocator: std.mem.Allocator, property: Property) !?ExitLeaf {
            var result: ?ExitLeaf = null;
            for (self.binding, 0..) |_, formal| {
                const input = self.effect.ports[formal];
                if (input.kind != property.kind and !input.sharesFrontier(property)) continue;
                if (self.effect.exitPreservesEntry(formal)) continue;
                const actual_property = try self.resolve(formal, property.region, allocator) orelse continue;
                if (!std.meta.eql(actual_property, property)) continue;
                const value = try self.exit(allocator, formal) orelse return null;
                if (self.retains(formal, property, value)) continue;
                if (result) |previous| if (!std.meta.eql(previous, value)) return null;
                result = value;
            }
            return result orelse .{ .entry = property };
        }

        fn exit(self: BoundView, allocator: ?std.mem.Allocator, port: usize) !?ExitLeaf {
            return switch (try self.leaf(self.effect.outputs.items[port], allocator) orelse return null) {
                .input => |index| .{ .entry = try self.resolve(index, null, allocator) orelse return null },
                // Identical to binding a storage name on the call edge.
                // A captured selection denotes its entry origin, not the
                // address of the temporary holding the reference.
                .storage_identity => |index| blk: {
                    if (index < self.origins.len) if (self.origins[index]) |origin|
                        break :blk if (origin.member == null and origin.through == null) .{ .entry = origin.origin } else null;
                    break :blk .{ .storage_identity = self.actual(index) orelse return null };
                },
                .constant => |value| .{ .boolean = value },
                .fresh => |name| .{ .fresh = name },
                .vacant_custody => .vacant_custody,
                .absent_observation => .absent_observation,
                else => null,
            };
        }
    };

    // Normal exits determine the cleanup delta. A transfer is a linear
    // relation between places, not two independent flag assignments.
    pub const OwnerExit = union(enum) {
        preserved,
        vacant,
        received: struct { source: Property, renewed: bool },

        pub fn resolve(view: BoundView, allocator: std.mem.Allocator, region: u32) !OwnerExit {
            const state = try view.post(allocator, .{ .region = region, .kind = .occupancy }) orelse return error.UnsupportedBody;
            const token = try view.post(allocator, .{ .region = region, .kind = .custody }) orelse return error.UnsupportedBody;
            const version = try view.post(allocator, .{ .region = region, .kind = .generation }) orelse return error.UnsupportedBody;
            const backing = try view.post(allocator, .{ .region = region, .kind = .backing_valid }) orelse return error.UnsupportedBody;
            if (backing != .entry or backing.entry.region != region or backing.entry.kind != .backing_valid) return error.UnsupportedBody;
            const renewed = version == .fresh;
            if (!renewed and (version != .entry or version.entry.region != region or version.entry.kind != .generation)) return error.UnsupportedBody;
            if (state == .entry and state.entry.region == region and state.entry.kind == .occupancy and
                token == .entry and token.entry.region == region and token.entry.kind == .custody and !renewed) return .preserved;
            // A temporary can be vacant on both sides of the call and
            // still have a renewed generation. Framing folded the known
            // occupancy back to its input, so recover its checked value.
            const occupied = switch (state) {
                .boolean => |value| value,
                .entry => |input| if (view.required(input, false)) false else if (view.required(input, true)) true else return error.UnsupportedBody,
                else => return error.UnsupportedBody,
            };
            if (occupied == false and token == .vacant_custody and renewed) return .vacant;
            if (occupied == true and token == .entry and token.entry.kind.isCustody())
                return .{ .received = .{ .source = token.entry, .renewed = renewed } };
            return error.UnsupportedBody;
        }
    };

    /// Inspect a normal exit under a particular storage binding. Entry
    /// obligations remain in the summary and must be discharged separately.
    pub fn exitLeaf(self: *const EffectSummary, port: usize, mapping: []const u32, overlap: ?StorageOverlap) ?ExitLeaf {
        if (!self.has_normal_exit) return null;
        return switch (self.resolveLeafWithInput(self.outputs.items[port], mapping, overlap, null) orelse return null) {
            .input => |index| .{ .entry = self.ports[index] },
            .lifetime_root => |base| switch (self.resolveLeafWithInput(base, mapping, overlap, null) orelse return null) {
                .storage_identity => |index| .{ .lifetime_root = self.ports[index] },
                else => null,
            },
            .storage_identity => |index| .{ .storage_identity = self.ports[index] },
            .ambient, .interior, .dependent, .restricted, .borrowed, .projected, .suspended => null,
            .constant => |value| .{ .boolean = value },
            .fresh => |name| .{ .fresh = name },
            .fresh_receipt => |name| .{ .fresh_receipt = name },
            .fresh_custody => |name| .{ .fresh_custody = name },
            .vacant_custody => .vacant_custody,
            .absent_observation => .absent_observation,
            .absent_receipt => .absent_receipt,
            .product, .member, .select, .column, .draw => unreachable,
        };
    }

    pub fn isEntryDecision(self: *const EffectSummary, check: Check, input_count: usize) bool {
        if (check.origin != null or check.other != null or check.use != .predicate) return false;
        return switch (self.nodes.items[@intFromEnum(check.operand)]) {
            .input => |index| index < input_count and self.ports[index].kind.isControl(),
            else => false,
        };
    }

    // At an entry or a contract we can supply a grant on every branch.
    // Peel only the neutral arms inserted by factorPair. An arbitrary
    // choice of obligations still needs both proofs. This query does
    // not change the guard or make a conditional consumption definite.
    fn sufficientOperand(self: *const EffectSummary, check: Check) Node {
        var term = self.nodes.items[@intFromEnum(check.operand)];
        if (check.use != .predicate or !check.expected) return term;
        const bypass = check.other orelse Id.yes;
        while (term == .select) {
            const branch = term.select;
            const child = if (branch.value == bypass)
                branch.fallback
            else if (branch.fallback == bypass)
                branch.value
            else
                break;
            term = self.nodes.items[@intFromEnum(child)];
        }
        return term;
    }

    pub fn ambientRequirement(self: *const EffectSummary, check: Check) ?Property {
        if (!check.expected or check.other != null or check.origin == null) return null;
        return switch (self.sufficientOperand(check)) {
            .ambient => |permission| permission,
            else => null,
        };
    }

    pub const AccessBounds = struct {
        writable: *const std.DynamicBitSetUnmanaged,
        readable: ?*const std.DynamicBitSetUnmanaged = null,
        linear: ?*const std.DynamicBitSetUnmanaged = null,
        /// A logical authorization may be outside the memory footprint
        /// only when the caller still applies the full precondition.
        retains_checks: bool = false,

        fn readableAt(self: AccessBounds, ordinal: u32) bool {
            const permissions = self.readable orelse return true;
            return ordinal < permissions.capacity() and permissions.isSet(ordinal);
        }
    };

    /// Check every obligation, including those on paths without an exit.
    pub fn requiresOnlyAccess(self: *const EffectSummary, bounds: AccessBounds) bool {
        for (self.checks.items) |check| {
            if ((check.use == .lend or check.use == .invalidate) and !bounds.retains_checks) return false;
            if (check.origin == null and check.use != .copied) continue;
            const term = self.sufficientOperand(check);
            if (term != .input or term.input >= bounds.writable.capacity()) return false;
            const property = self.ports[term.input];
            if (check.use == .authorization and check.expected and check.other == null and bounds.retains_checks) continue;
            if (bounds.linear) |moved| if (moved.isSet(term.input)) {
                if (check.use == .copied) {
                    if (property.kind != .execution_receipt or !bounds.readableAt(term.input)) return false;
                    continue;
                }
                if (property.kind == .value_occupied and check.expected and check.other == null) continue;
                if (check.other) |id| {
                    const other = self.nodes.items[@intFromEnum(id)];
                    if (!check.expected and property.kind == .value_custody and other == .vacant_custody) continue;
                    if (!check.expected and property.kind == .execution_receipt and other == .absent_receipt and bounds.readableAt(term.input)) continue;
                }
            };
            if (!check.expected) return false;
            // Erasure cannot silently discharge a liveness check on a
            // capture. Only an access made by the caller checks its saved
            // generation and backing. A direct call keeps its own checks.
            if (!bounds.retains_checks and !bounds.readableAt(term.input)) return false;
            if (check.other) |id| {
                const other = self.nodes.items[@intFromEnum(id)];
                if (other != .input) return false;
                const peer = self.ports[other.input];
                if (other.input >= bounds.writable.capacity() or peer.region != property.region or !((property.kind == .generation and peer.kind == .generation_snapshot) or
                    (peer.kind == .generation and property.kind == .generation_snapshot))) return false;
            } else switch (property.kind) {
                .backing_valid => {},
                .occupancy, .read_authority => if (!bounds.readableAt(term.input)) return false,
                .authority => if (!bounds.writable.isSet(term.input)) return false,
                else => return false,
            }
        }
        return true;
    }

    pub const EntryRequirement = struct { property: Property, expected: bool };

    pub fn deniedByWorker(self: *const EffectSummary, check: Check) bool {
        const grant = self.nodes.items[@intFromEnum(check.operand)];
        if (grant != .suspended) return false;
        const receipt = self.nodes.items[@intFromEnum(grant.suspended.parts[1])];
        return receipt == .fresh_receipt and receipt.fresh_receipt.worker != null;
    }

    pub fn entryRequirement(self: *const EffectSummary, check: Check) ?EntryRequirement {
        if (check.origin == null or check.other != null or check.use != .predicate) return null;
        const operand = self.nodes.items[@intFromEnum(check.operand)];
        if (operand != .input) return null;
        return .{ .property = self.ports[operand.input], .expected = check.expected };
    }

    /// Compare a legacy boundary's ordered requirements with the publication.
    /// A guard, derived predicate or generation check requires a richer boundary.
    pub fn matchesEntryRequirements(self: *const EffectSummary, expected: []const EntryRequirement) bool {
        if (self.checks.items.len != expected.len) return false;
        for (self.checks.items, expected) |check, requirement| {
            const actual = self.entryRequirement(check) orelse return false;
            if (!std.meta.eql(actual, requirement)) return false;
        }
        return true;
    }

    /// Read one normal exit after checking the same entry and bindings.
    pub fn readExit(self: *const EffectSummary, port: usize, mapping: []const u32, input: anytype, invocation: u64, overlap: ?StorageOverlap) Value {
        var term = self.outputs.items[port];
        if (self.ports[port].kind.isGrant()) grants: while (true) {
            const grant = self.resolveLeafWithInput(term, mapping, overlap, input).?;
            if (grant != .suspended) break;
            const token = self.valueAt(grant.suspended.parts[1], mapping, input, invocation, overlap);
            for (self.checks.items) |root| {
                if (root.use.suspension() != grant.suspended.until) continue;
                if (std.meta.eql(token, self.valueAt(root.operand, mapping, input, invocation, overlap))) {
                    term = grant.suspended.parts[0];
                    continue :grants;
                }
            }
            break;
        };
        return self.valueAt(term, mapping, input, invocation, overlap);
    }

    fn executeWithOverlap(self: *const EffectSummary, mapping: []const u32, input: anytype, output: anytype, invocation: u64, overlap: ?StorageOverlap) Outcome {
        std.debug.assert(input.len == self.ports.len and output.len == self.ports.len);
        const checked = self.checkEntry(mapping, input, invocation, overlap);
        if (checked != .normal) return checked;
        for (output, 0..) |*value, port| {
            const result = self.readExit(port, mapping, input, invocation, overlap);
            value.* = if (@TypeOf(value.*) == bool) result.boolean else result;
        }
        return .normal;
    }
};

/// Test fixtures record elementary instructions without building a second graph.
const InstructionList = struct {
    operations: std.ArrayList(elementary.Instruction) = .empty,

    const Stream = struct {
        instructions: []const elementary.Instruction,
        guard: ?usize,
        index: usize = 0,

        fn next(self: *Stream, _: std.mem.Allocator) error{}!?elementary.Instruction {
            if (self.index == self.instructions.len) return null;
            defer self.index += 1;
            var instruction = self.instructions[self.index];
            if (self.guard == self.index) instruction.diagnostic = null;
            return instruction;
        }
    };

    fn deinit(self: *InstructionList, allocator: std.mem.Allocator) void {
        self.operations.deinit(allocator);
    }

    fn emit(self: *InstructionList, allocator: std.mem.Allocator, target: Property, action: elementary.Action) !void {
        try self.emitOperands(allocator, target, target, null, action);
    }

    fn emitFrom(self: *InstructionList, allocator: std.mem.Allocator, target: Property, source: Property, action: elementary.Action) !void {
        try self.emitOperands(allocator, target, source, null, action);
    }

    fn emitOperands(self: *InstructionList, allocator: std.mem.Allocator, target: Property, source: Property, other: ?Property, action: elementary.Action) !void {
        try self.operations.append(allocator, .{
            .operation = .{ .property = .{ .target = target, .source = source, .other = other, .action = action } },
            .diagnostic = switch (action) {
                .require, .require_identity, .require_available, .consume_receipt, .acquire_custody, .destroy_custody, .move_linear => @enumFromInt(self.operations.items.len),
                else => null,
            },
        });
    }
};

test "sparse compositional graph checks alias conditions without enumerating partitions" {
    const allocator = std.testing.allocator;
    const ports = [_]Property{
        .{ .region = 0, .kind = .occupancy },
        .{ .region = 1, .kind = .occupancy },
        .{ .region = 2, .kind = .occupancy },
    };
    var effect = effect: {
        var block: InstructionList = .{};
        defer block.deinit(allocator);
        for (0..4096) |_| try block.emit(allocator, ports[0], .{ .set = true });
        try block.emit(allocator, ports[1], .{ .require = true });
        try block.emit(allocator, ports[2], .{ .set = false });
        try block.emit(allocator, ports[1], .{ .require = true });
        break :effect try EffectSummary.publish(allocator, &block, &ports);
    };
    defer effect.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), effect.checks.items.len);
    try std.testing.expect(effect.nodes.items.len < 12);
    for ([_][3]u32{ .{ 0, 0, 0 }, .{ 0, 0, 1 }, .{ 0, 1, 0 }, .{ 0, 1, 1 }, .{ 0, 1, 2 } }) |mapping| {
        for (0..8) |bits| {
            var storage = [3]bool{ bits & 1 != 0, bits & 2 != 0, bits & 4 != 0 };
            const input = [3]bool{ storage[mapping[0]], storage[mapping[1]], storage[mapping[2]] };
            const expected: ?DiagnosticId = expected: {
                storage[mapping[0]] = true;
                if (!storage[mapping[1]]) break :expected @enumFromInt(4096);
                storage[mapping[2]] = false;
                if (!storage[mapping[1]]) break :expected @enumFromInt(4098);
                break :expected null;
            };
            var output: [3]bool = undefined;
            try std.testing.expectEqual(expected, effect.apply(&mapping, &input, &output));
            if (expected == null)
                try std.testing.expectEqual([3]bool{ storage[mapping[0]], storage[mapping[1]], storage[mapping[2]] }, output);
        }
    }
}

test "sparse compositional graph composes alias DAG roots and releases both operands" {
    const allocator = std.testing.allocator;
    const a: Property = .{ .region = 1, .kind = .occupancy };
    const b: Property = .{ .region = 2, .kind = .occupancy };
    const ports = [_]Property{ a, b };
    var effect = effect: {
        var prefix: InstructionList = .{};
        defer prefix.deinit(allocator);
        try prefix.emit(allocator, a, .{ .require = false });
        try prefix.emit(allocator, a, .{ .set = true });
        var suffix: InstructionList = .{};
        defer suffix.deinit(allocator);
        try suffix.emit(allocator, b, .{ .require = true });
        suffix.operations.items[0].diagnostic = @enumFromInt(7);
        try suffix.emit(allocator, a, .{ .set = false });
        var left = try EffectSummary.publish(allocator, &prefix, &ports);
        defer left.deinit(allocator);
        var right = try EffectSummary.publish(allocator, &suffix, &ports);
        defer right.deinit(allocator);
        break :effect try left.then(allocator, &right);
    };
    defer effect.deinit(allocator);
    for ([_][2]u32{ .{ 0, 0 }, .{ 0, 1 } }) |mapping| {
        for (0..4) |bits| {
            const values = [2]bool{ bits & 1 != 0, bits & 2 != 0 };
            const input = [2]bool{ values[mapping[0]], values[mapping[1]] };
            var output: [2]bool = undefined;
            var expected = values;
            const failure: ?DiagnosticId = failure: {
                if (expected[mapping[0]]) break :failure @enumFromInt(0);
                expected[mapping[0]] = true;
                if (!expected[mapping[1]]) break :failure @enumFromInt(7);
                expected[mapping[0]] = false;
                break :failure null;
            };
            try std.testing.expectEqual(failure, effect.apply(&mapping, &input, &output));
            if (failure == null)
                try std.testing.expectEqual([2]bool{ expected[mapping[0]], expected[mapping[1]] }, output);
        }
    }
}

test "sparse compositional graph composition releases the copied terms it overwrites" {
    const allocator = std.testing.allocator;
    var ports: [128]Property = undefined;
    for (&ports, 0..) |*port, index|
        port.* = .{ .region = @intCast(index), .kind = .occupancy };

    var prefix: InstructionList = .{};
    defer prefix.deinit(allocator);
    try prefix.emit(allocator, ports[0], .{ .require = true });
    var small = try EffectSummary.publish(allocator, &prefix, &ports);
    defer small.deinit(allocator);
    for (ports, 0..) |port, index|
        try prefix.emit(allocator, port, .{ .set = index % 2 == 0 });
    var large = try EffectSummary.publish(allocator, &prefix, &ports);
    defer large.deinit(allocator);
    try std.testing.expect(large.nodes.items.len >= 4096);

    var overwrite: InstructionList = .{};
    defer overwrite.deinit(allocator);
    for (ports) |port| try overwrite.emit(allocator, port, .{ .set = false });
    var suffix = try EffectSummary.publish(allocator, &overwrite, &ports);
    defer suffix.deinit(allocator);

    var small_alloc = std.testing.FailingAllocator.init(allocator, .{});
    var small_result = try small.then(small_alloc.allocator(), &suffix);
    defer small_result.deinit(small_alloc.allocator());
    var large_alloc = std.testing.FailingAllocator.init(allocator, .{});
    var large_result = try large.then(large_alloc.allocator(), &suffix);
    defer large_result.deinit(large_alloc.allocator());
    try std.testing.expectEqual(small_alloc.allocated_bytes - small_alloc.freed_bytes, large_alloc.allocated_bytes - large_alloc.freed_bytes);
    try std.testing.expectEqualSlices(EffectSummary.Node, small_result.nodes.items, large_result.nodes.items);
    try std.testing.expectEqualSlices(EffectSummary.Check, small_result.checks.items, large_result.checks.items);
    try std.testing.expectEqualSlices(EffectSummary.Id, small_result.outputs.items, large_result.outputs.items);
}

test "sparse compositional graph removes repeated alias predicates at the seam" {
    const allocator = std.testing.allocator;
    const a: Property = .{ .region = 1, .kind = .occupancy };
    const b: Property = .{ .region = 2, .kind = .occupancy };
    const ports = [_]Property{ a, b };

    var clear_block: InstructionList = .{};
    defer clear_block.deinit(allocator);
    try clear_block.emit(allocator, a, .{ .set = false });
    var clear = try EffectSummary.publish(allocator, &clear_block, &ports);
    defer clear.deinit(allocator);
    var set_block: InstructionList = .{};
    defer set_block.deinit(allocator);
    try set_block.emit(allocator, a, .{ .set = true });
    var set = try EffectSummary.publish(allocator, &set_block, &ports);
    defer set.deinit(allocator);

    var result = try clear.then(allocator, &set);
    defer result.deinit(allocator);
    for (0..4096) |index| {
        const last = index % 2 != 0;
        const next = try result.then(allocator, if (last) &set else &clear);
        result.deinit(allocator);
        result = next;
        try std.testing.expectEqual(@as(usize, 4), result.nodes.items.len);
        for ([_][2]u32{ .{ 0, 0 }, .{ 0, 1 } }) |mapping| {
            for ([_]bool{ false, true }) |initial| {
                var output: [2]bool = undefined;
                try std.testing.expectEqual(null, result.apply(&mapping, &.{ initial, initial }, &output));
                try std.testing.expectEqual([2]bool{ last, if (mapping[1] == 0) last else initial }, output);
            }
        }
    }
}

test "sparse compositional graph reduces obligations on paths that passed earlier checks" {
    const allocator = std.testing.allocator;
    const port: Property = .{ .region = 1, .kind = .occupancy };
    var block: InstructionList = .{};
    defer block.deinit(allocator);
    try block.emit(allocator, port, .{ .require = true });
    block.operations.items[0].diagnostic = @enumFromInt(17);
    var first = try EffectSummary.publish(allocator, &block, &.{port});
    defer first.deinit(allocator);

    block.operations.items[0].diagnostic = @enumFromInt(23);
    var later = try EffectSummary.publish(allocator, &block, &.{port});
    defer later.deinit(allocator);
    var result = try first.then(allocator, &later);
    defer result.deinit(allocator);
    for (0..4096) |_| {
        const next = try result.then(allocator, &later);
        result.deinit(allocator);
        result = next;
    }
    try std.testing.expectEqual(@as(usize, 1), result.checks.items.len);
    var output: [1]bool = undefined;
    try std.testing.expectEqual(@as(DiagnosticId, @enumFromInt(17)), result.apply(&.{0}, &.{false}, &output).?);
    try std.testing.expectEqual(null, result.apply(&.{0}, &.{true}, &output));
    try std.testing.expect(output[0]);

    block.operations.items[0].operation.property.action = .{ .require = false };
    var opposite = try EffectSummary.publish(allocator, &block, &.{port});
    defer opposite.deinit(allocator);
    var terminal = try result.then(allocator, &opposite);
    defer terminal.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), terminal.outputs.items.len);
    try std.testing.expectEqual(@as(DiagnosticId, @enumFromInt(17)), terminal.apply(&.{0}, &.{false}, &output).?);
    try std.testing.expectEqual(@as(DiagnosticId, @enumFromInt(23)), terminal.apply(&.{0}, &.{true}, &output).?);
}

test "sparse compositional graph projects checked values only on normal exits" {
    const allocator = std.testing.allocator;
    const a: Property = .{ .region = 1, .kind = .occupancy };
    const b: Property = .{ .region = 2, .kind = .occupancy };
    const ports = [_]Property{ a, b };

    var clear_block: InstructionList = .{};
    defer clear_block.deinit(allocator);
    try clear_block.emit(allocator, a, .{ .set = false });
    var clear = try EffectSummary.publish(allocator, &clear_block, &ports);
    defer clear.deinit(allocator);

    var check_block: InstructionList = .{};
    defer check_block.deinit(allocator);
    try check_block.emit(allocator, b, .{ .require = true });
    check_block.operations.items[0].diagnostic = @enumFromInt(17);
    var check = try EffectSummary.publish(allocator, &check_block, &ports);
    defer check.deinit(allocator);

    try std.testing.expectEqual(EffectSummary.Id.yes, check.outputs.items[1]);
    var result = try check.then(allocator, &clear);
    defer result.deinit(allocator);
    // A write to a can change b after the check when the ports alias.
    try std.testing.expect(result.outputs.items[1] != .yes);
    for ([_][2]u32{ .{ 0, 0 }, .{ 0, 1 } }) |mapping| {
        var output: [2]bool = undefined;
        try std.testing.expectEqual(@as(DiagnosticId, @enumFromInt(17)), result.apply(&mapping, &.{ false, false }, &output).?);
        try std.testing.expectEqual(null, result.apply(&mapping, &.{ true, true }, &output));
        try std.testing.expectEqual([2]bool{ false, mapping[1] != 0 }, output);
    }

    check_block.operations.items[0].diagnostic = @enumFromInt(23);
    var later = try EffectSummary.publish(allocator, &check_block, &ports);
    defer later.deinit(allocator);
    var composed = try result.then(allocator, &later);
    defer composed.deinit(allocator);
    try std.testing.expectEqual(EffectSummary.Id.yes, composed.outputs.items[1]);
    var output: [2]bool = undefined;
    try std.testing.expectEqual(@as(DiagnosticId, @enumFromInt(23)), composed.apply(&.{ 0, 0 }, &.{ true, true }, &output).?);
}

test "sparse compositional graph imports a deep alias chain without recursive traversal" {
    const allocator = std.testing.allocator;
    const count = 32_768;
    const ports = try allocator.alloc(Property, count + 1);
    var prefix: EffectSummary = .{ .ports = ports };
    defer prefix.deinit(allocator);
    try prefix.nodes.appendSlice(allocator, &.{ .{ .constant = false }, .{ .constant = true }, .{ .input = 0 } });
    var chain: EffectSummary.Id = @enumFromInt(2);
    for (ports, 0..) |*port, index| {
        port.* = .{ .region = @intCast(index), .kind = .occupancy };
        if (index == 0) continue;
        const next: EffectSummary.Id = @enumFromInt(prefix.nodes.items.len);
        try prefix.nodes.append(allocator, .{ .select = .{
            .read = 0,
            .write = @intCast(index),
            .value = if (index % 2 == 0) .yes else .no,
            .fallback = chain,
        } });
        chain = next;
    }
    try prefix.outputs.resize(allocator, ports.len);
    @memset(prefix.outputs.items, .no);
    prefix.outputs.items[0] = chain;

    // The suffix observes the deep term via an entry leaf and returns
    // the prefix outputs unchanged.
    var empty: InstructionList = .{};
    defer empty.deinit(allocator);
    var identity = try EffectSummary.publish(allocator, &empty, ports);
    defer identity.deinit(allocator);
    var result = try prefix.then(allocator, &identity);
    defer result.deinit(allocator);
    try std.testing.expectEqual(prefix.nodes.items.len, result.nodes.items.len);
    const mapping = try allocator.alloc(u32, ports.len);
    defer allocator.free(mapping);
    for (mapping, 0..) |*entry, index| entry.* = @intCast(index);
    const input = try allocator.alloc(bool, ports.len);
    defer allocator.free(input);
    @memset(input, false);
    try std.testing.expect(!result.evaluate(result.outputs.items[0], mapping, input));
    mapping[count] = 0;
    try std.testing.expect(result.evaluate(result.outputs.items[0], mapping, input));
}

test "sparse compositional graph shares a reduced identity composition without allocating" {
    const allocator = std.testing.allocator;
    const port: Property = .{ .region = 1, .kind = .occupancy };
    var effect_alloc = std.testing.FailingAllocator.init(allocator, .{});
    var no_alloc = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    var result = blk: {
        var block: InstructionList = .{};
        defer block.deinit(allocator);
        var identity = try EffectSummary.publish(allocator, &block, &.{port});
        defer identity.deinit(allocator);

        try block.emit(allocator, port, .{ .require = true });
        var effect = try EffectSummary.publish(effect_alloc.allocator(), &block, &.{port});
        defer effect.deinit(effect_alloc.allocator());
        var shared = try identity.then(no_alloc.allocator(), &effect);
        defer shared.deinit(no_alloc.allocator());
        var retained = try shared.then(no_alloc.allocator(), &identity);
        errdefer retained.deinit(no_alloc.allocator());
        try std.testing.expectEqual(effect.nodes.items.ptr, retained.nodes.items.ptr);
        break :blk retained;
    };
    defer result.deinit(no_alloc.allocator());
    try std.testing.expectEqual(@as(usize, 0), no_alloc.allocations);
    var output: [1]bool = undefined;
    try std.testing.expect(result.apply(&.{0}, &.{false}, &output) != null);
    try std.testing.expectEqual(null, result.apply(&.{0}, &.{true}, &output));
}

test "sparse compositional graph releases the suffix after a terminal prefix" {
    const allocator = std.testing.allocator;
    const port: Property = .{ .region = 1, .kind = .occupancy };
    var prefix_block: InstructionList = .{};
    defer prefix_block.deinit(allocator);
    try prefix_block.emit(allocator, port, .{ .require = true });
    try prefix_block.emit(allocator, port, .{ .require = false });
    prefix_block.operations.items[0].diagnostic = @enumFromInt(17);
    prefix_block.operations.items[1].diagnostic = @enumFromInt(23);
    var prefix = try EffectSummary.publish(allocator, &prefix_block, &.{port});
    defer prefix.deinit(allocator);

    var suffix_alloc = std.testing.FailingAllocator.init(allocator, .{});
    var no_alloc = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    var result = blk: {
        var suffix_block: InstructionList = .{};
        defer suffix_block.deinit(allocator);
        try suffix_block.emit(allocator, port, .{ .set = true });
        var suffix = try EffectSummary.publish(suffix_alloc.allocator(), &suffix_block, &.{port});
        defer suffix.deinit(suffix_alloc.allocator());
        break :blk try prefix.then(no_alloc.allocator(), &suffix);
    };
    defer result.deinit(no_alloc.allocator());
    try std.testing.expectEqual(suffix_alloc.allocated_bytes, suffix_alloc.freed_bytes);
    try std.testing.expectEqual(prefix.checks.items.ptr, result.checks.items.ptr);
    try std.testing.expectEqual(@as(usize, 0), result.outputs.items.len);
    var output: [1]bool = undefined;
    try std.testing.expectEqual(@as(?DiagnosticId, @enumFromInt(17)), result.apply(&.{0}, &.{false}, &output));
    try std.testing.expectEqual(@as(?DiagnosticId, @enumFromInt(23)), result.apply(&.{0}, &.{true}, &output));
}

test "sparse compositional graph bounds interleaved writes under all alias partitions" {
    const allocator = std.testing.allocator;
    const ports = [_]Property{
        .{ .region = 1, .kind = .occupancy },
        .{ .region = 2, .kind = .occupancy },
        .{ .region = 3, .kind = .occupancy },
    };
    var block: InstructionList = .{};
    defer block.deinit(allocator);
    try block.emit(allocator, ports[0], .{ .set = false });
    try block.emit(allocator, ports[1], .{ .set = true });
    var body = try EffectSummary.publish(allocator, &block, &ports);
    defer body.deinit(allocator);

    var result = body.share();
    defer result.deinit(allocator);
    for (0..4096) |_| {
        const next = try result.then(allocator, &body);
        result.deinit(allocator);
        result = next;
        try std.testing.expectEqual(body.nodes.items.len, result.nodes.items.len);
    }
    const partitions = [_][3]u32{
        .{ 0, 0, 0 }, .{ 0, 0, 1 }, .{ 0, 1, 0 }, .{ 0, 1, 1 }, .{ 0, 1, 2 },
    };
    for (partitions) |mapping| {
        for (0..8) |bits| {
            var storage = [3]bool{ bits & 1 != 0, bits & 2 != 0, bits & 4 != 0 };
            const input = [3]bool{ storage[mapping[0]], storage[mapping[1]], storage[mapping[2]] };
            storage[mapping[0]] = false;
            storage[mapping[1]] = true;
            var output: [3]bool = undefined;
            try std.testing.expectEqual(null, result.apply(&mapping, &input, &output));
            try std.testing.expectEqual([3]bool{ storage[mapping[0]], storage[mapping[1]], storage[mapping[2]] }, output);
        }
    }
}

test "sparse compositional graph agrees with concrete execution under either grouping" {
    const allocator = std.testing.allocator;
    const ports = [_]Property{
        .{ .region = 1, .kind = .occupancy },
        .{ .region = 2, .kind = .occupancy },
        .{ .region = 3, .kind = .occupancy },
    };
    const Instruction = struct {
        port: usize,
        action: elementary.Action,
        source: usize,

        fn decode(index: usize) @This() {
            const width = 4 + ports.len;
            const port = index / width;
            const operation = index % width;
            return switch (operation) {
                0, 1 => .{ .port = port, .action = .{ .require = operation == 1 }, .source = port },
                2, 3 => .{ .port = port, .action = .{ .set = operation == 3 }, .source = port },
                else => .{ .port = port, .action = .copy, .source = operation - 4 },
            };
        }

        fn publish(self: @This(), gpa: std.mem.Allocator, origin: DiagnosticId) !EffectSummary {
            var block: InstructionList = .{};
            defer block.deinit(gpa);
            try block.emitFrom(gpa, ports[self.port], ports[self.source], self.action);
            if (self.action == .require) block.operations.items[0].diagnostic = origin;
            return EffectSummary.publish(gpa, &block, &ports);
        }
    };
    const choices = ports.len * (4 + ports.len);
    const partitions = [_][3]u32{
        .{ 0, 0, 0 }, .{ 0, 0, 1 }, .{ 0, 1, 0 }, .{ 0, 1, 1 }, .{ 0, 1, 2 },
    };
    for (0..choices * choices * choices) |program| {
        const operations = [3]Instruction{
            .decode(program % choices),
            .decode(program / choices % choices),
            .decode(program / (choices * choices)),
        };
        var first = try operations[0].publish(allocator, @enumFromInt(0));
        defer first.deinit(allocator);
        var second = try operations[1].publish(allocator, @enumFromInt(1));
        defer second.deinit(allocator);
        var third = try operations[2].publish(allocator, @enumFromInt(2));
        defer third.deinit(allocator);
        var pair_left = try first.then(allocator, &second);
        defer pair_left.deinit(allocator);
        var pair_right = try second.then(allocator, &third);
        defer pair_right.deinit(allocator);
        var left = try pair_left.then(allocator, &third);
        defer left.deinit(allocator);
        var right = try first.then(allocator, &pair_right);
        defer right.deinit(allocator);

        for (partitions) |mapping| {
            for (0..8) |bits| {
                var storage = [3]bool{ bits & 1 != 0, bits & 2 != 0, bits & 4 != 0 };
                const input = [3]bool{ storage[mapping[0]], storage[mapping[1]], storage[mapping[2]] };
                const diagnostic: ?DiagnosticId = execute: {
                    for (operations, 0..) |op, index| {
                        const place = &storage[mapping[op.port]];
                        switch (op.action) {
                            .set => |value| place.* = value,
                            .copy => place.* = storage[mapping[op.source]],
                            .require => |expected| if (place.* != expected) break :execute @enumFromInt(index),
                            else => unreachable,
                        }
                    }
                    break :execute null;
                };
                for ([_]*const EffectSummary{ &left, &right }) |summary| {
                    var output: [3]bool = undefined;
                    try std.testing.expectEqual(diagnostic, summary.apply(&mapping, &input, &output));
                    if (diagnostic == null)
                        try std.testing.expectEqual([3]bool{ storage[mapping[0]], storage[mapping[1]], storage[mapping[2]] }, output);
                }
            }
        }
    }
}

test "sparse compositional graph composes copies of evaluated storage snapshots" {
    const allocator = std.testing.allocator;
    const a: Property = .{ .region = 1, .kind = .occupancy };
    const b: Property = .{ .region = 2, .kind = .occupancy };
    const c: Property = .{ .region = 3, .kind = .occupancy };
    const ports = [_]Property{ a, b, c };

    var initialize: InstructionList = .{};
    defer initialize.deinit(allocator);
    try initialize.emit(allocator, c, .{ .set = true });
    var first = try EffectSummary.publish(allocator, &initialize, &ports);
    defer first.deinit(allocator);

    var copy: InstructionList = .{};
    defer copy.deinit(allocator);
    try copy.emitFrom(allocator, b, a, .copy);
    try copy.emit(allocator, a, .{ .set = false });
    var second = try EffectSummary.publish(allocator, &copy, &ports);
    defer second.deinit(allocator);
    var result = try first.then(allocator, &second);
    defer result.deinit(allocator);

    for ([_][3]u32{ .{ 0, 0, 0 }, .{ 0, 0, 1 }, .{ 0, 1, 0 }, .{ 0, 1, 1 }, .{ 0, 1, 2 } }) |mapping| {
        for (0..8) |bits| {
            var storage = [3]bool{ bits & 1 != 0, bits & 2 != 0, bits & 4 != 0 };
            const input = [3]bool{ storage[mapping[0]], storage[mapping[1]], storage[mapping[2]] };
            storage[mapping[2]] = true;
            storage[mapping[1]] = storage[mapping[0]];
            storage[mapping[0]] = false;
            var output: [3]bool = undefined;
            try std.testing.expectEqual(null, result.apply(&mapping, &input, &output));
            try std.testing.expectEqual([3]bool{ storage[mapping[0]], storage[mapping[1]], storage[mapping[2]] }, output);
        }
    }
}

test "sparse compositional graph frees unobserved copy terms at publication" {
    const allocator = std.testing.allocator;
    const a: Property = .{ .region = 1, .kind = .occupancy };
    const b: Property = .{ .region = 2, .kind = .occupancy };
    const ports = [_]Property{ a, b };

    var block: InstructionList = .{};
    defer block.deinit(allocator);
    for (0..256) |_| {
        try block.emitFrom(allocator, a, b, .copy);
        try block.emitFrom(allocator, b, a, .copy);
    }
    try block.emit(allocator, a, .{ .set = false });
    try block.emit(allocator, b, .{ .set = false });
    var effect = try EffectSummary.publish(allocator, &block, &ports);
    defer effect.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), effect.nodes.capacity);
    try std.testing.expectEqualSlices(EffectSummary.Id, &.{ .no, .no }, effect.outputs.items);
}

test "sparse compositional graph compaction scratch follows live terms" {
    const allocator = std.testing.allocator;
    var allocated: [2]usize = undefined;
    for ([_]usize{ 1, 16_384 }, &allocated) |dead, *bytes| {
        var builder: EffectSummary.Builder = .{};
        var tracked = std.testing.FailingAllocator.init(allocator, .{});
        const gpa = tracked.allocator();
        defer builder.effect.deinit(gpa);
        try builder.effect.nodes.appendSlice(gpa, &.{ .{ .constant = false }, .{ .constant = true } });
        defer builder.uses.deinit(gpa);
        defer builder.interned.deinit(gpa);
        const producer = try builder.intern(gpa, .{ .input = 0 });
        var unused = try builder.intern(gpa, .{ .input = 1 });
        for (0..dead) |index| {
            unused = try builder.intern(gpa, .{ .select = .{
                .read = @intCast(index + 1),
                .write = 0,
                .value = unused,
                .fallback = producer,
            } });
        }
        const observed = try builder.intern(gpa, .{ .select = .{
            .read = 0,
            .write = @intCast(dead + 1),
            .value = producer,
            .fallback = .no,
        } });
        try builder.appendCheck(gpa, .{ .operand = observed, .expected = true, .origin = @enumFromInt(17) });
        const before = tracked.allocated_bytes;
        try builder.collect(gpa);
        bytes.* = tracked.allocated_bytes - before;
        try std.testing.expectEqual(@as(usize, 4), builder.effect.nodes.capacity);
        try std.testing.expectEqual(@as(EffectSummary.Id, @enumFromInt(3)), builder.effect.checks.items[0].operand);
        try std.testing.expectEqual(@as(u32, @intCast(dead + 1)), builder.effect.nodes.items[3].select.write);
        try std.testing.expectEqual(producer, builder.effect.nodes.items[3].select.value);
    }
    try std.testing.expectEqual(allocated[0], allocated[1]);
}

test "sparse compositional graph self copies preserve an existing effect under aliasing" {
    const allocator = std.testing.allocator;
    const a: Property = .{ .region = 1, .kind = .occupancy };
    const b: Property = .{ .region = 2, .kind = .occupancy };
    const ports = [_]Property{ a, b };

    var block: InstructionList = .{};
    defer block.deinit(allocator);
    try block.emit(allocator, a, .{ .set = true });
    var baseline_alloc = std.testing.FailingAllocator.init(allocator, .{});
    var baseline = try EffectSummary.publish(baseline_alloc.allocator(), &block, &ports);
    defer baseline.deinit(baseline_alloc.allocator());

    for (0..4096) |_| try block.emitFrom(allocator, b, b, .copy);
    var tracked = std.testing.FailingAllocator.init(allocator, .{});
    var effect = try EffectSummary.publish(tracked.allocator(), &block, &ports);
    defer effect.deinit(tracked.allocator());
    try std.testing.expectEqual(baseline_alloc.allocated_bytes, tracked.allocated_bytes);
    try std.testing.expectEqualSlices(EffectSummary.Node, baseline.nodes.items, effect.nodes.items);
    try std.testing.expectEqualSlices(EffectSummary.Id, baseline.outputs.items, effect.outputs.items);
    for ([_][2]u32{ .{ 0, 0 }, .{ 0, 1 } }) |mapping| {
        var output: [2]bool = undefined;
        try std.testing.expectEqual(null, effect.apply(&mapping, &.{ false, false }, &output));
        try std.testing.expectEqual([2]bool{ true, mapping[1] == 0 }, output);
    }
}

test "sparse compositional graph shares a prefix that proves a nonidentity suffix" {
    const allocator = std.testing.allocator;
    const a: Property = .{ .region = 1, .kind = .occupancy };
    const b: Property = .{ .region = 2, .kind = .occupancy };
    const ports = [_]Property{ a, b };

    var write: InstructionList = .{};
    defer write.deinit(allocator);
    try write.emit(allocator, a, .{ .set = true });
    var prefix = try EffectSummary.publish(allocator, &write, &ports);
    defer prefix.deinit(allocator);

    var checks: InstructionList = .{};
    defer checks.deinit(allocator);
    try checks.emit(allocator, a, .{ .require = true });
    var suffix = try EffectSummary.publish(allocator, &checks, &ports);
    defer suffix.deinit(allocator);
    try std.testing.expect(!suffix.identity);

    var no_alloc = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    var result = try prefix.then(no_alloc.allocator(), &suffix);
    defer result.deinit(no_alloc.allocator());
    try std.testing.expectEqual(prefix.nodes.items.ptr, result.nodes.items.ptr);

    // Requiring the potentially aliased b retains its obligation.
    try checks.emit(allocator, b, .{ .require = true });
    checks.operations.items[1].diagnostic = @enumFromInt(17);
    var conditional = try EffectSummary.publish(allocator, &checks, &ports);
    defer conditional.deinit(allocator);
    var general = try prefix.then(allocator, &conditional);
    defer general.deinit(allocator);
    var output: [2]bool = undefined;
    try std.testing.expectEqual(@as(?DiagnosticId, @enumFromInt(17)), general.apply(&.{ 0, 1 }, &.{ false, false }, &output));
    try std.testing.expectEqual(null, general.apply(&.{ 0, 0 }, &.{ false, false }, &output));
}

test "sparse compositional graph preserves a residual suffix diagnostic in an independent graph" {
    const allocator = std.testing.allocator;
    const a: Property = .{ .region = 1, .kind = .occupancy };
    const b: Property = .{ .region = 2, .kind = .occupancy };
    const ports = [_]Property{ a, b };

    var result = blk: {
        var write: InstructionList = .{};
        defer write.deinit(allocator);
        try write.emit(allocator, a, .{ .set = true });
        var prefix = try EffectSummary.publish(allocator, &write, &ports);
        defer prefix.deinit(allocator);

        var check: InstructionList = .{};
        defer check.deinit(allocator);
        try check.emit(allocator, b, .{ .require = true });
        check.operations.items[0].diagnostic = @enumFromInt(17);
        var suffix = try EffectSummary.publish(allocator, &check, &ports);
        defer suffix.deinit(allocator);
        var composed = try prefix.then(allocator, &suffix);
        errdefer composed.deinit(allocator);
        try std.testing.expect(prefix.nodes.items.ptr != composed.nodes.items.ptr);
        try std.testing.expect(prefix.outputs.items.ptr != composed.outputs.items.ptr);
        try std.testing.expectEqual(@as(usize, 1), composed.checks.items.len);
        break :blk composed;
    };
    defer result.deinit(allocator);
    var output: [2]bool = undefined;
    try std.testing.expectEqual(@as(?DiagnosticId, @enumFromInt(17)), result.apply(&.{ 0, 1 }, &.{ false, false }, &output));
    try std.testing.expectEqual(null, result.apply(&.{ 0, 0 }, &.{ false, false }, &output));
    try std.testing.expectEqual([2]bool{ true, true }, output);
}

test "sparse compositional graph copies large term pools without retaining operand graphs" {
    const allocator = std.testing.allocator;
    var ports: [128]Property = undefined;
    for (&ports, 0..) |*port, index|
        port.* = .{ .region = @intCast(index), .kind = .occupancy };

    var check: InstructionList = .{};
    defer check.deinit(allocator);
    try check.emit(allocator, ports[127], .{ .require = true });
    var suffix = try EffectSummary.publish(allocator, &check, &ports);
    defer suffix.deinit(allocator);

    for ([_]usize{ 1, 127 }) |writes| {
        var prefix_alloc = std.testing.FailingAllocator.init(allocator, .{});
        var composition_alloc = std.testing.FailingAllocator.init(allocator, .{});
        const prefix_gpa = prefix_alloc.allocator();
        const composition_gpa = composition_alloc.allocator();
        {
            var composed, const retained_bytes = blk: {
                var block: InstructionList = .{};
                defer block.deinit(allocator);
                for (ports[0..writes], 0..) |port, index|
                    try block.emit(allocator, port, .{ .set = index % 2 == 0 });
                var prefix = try EffectSummary.publish(prefix_gpa, &block, &ports);
                defer prefix.deinit(prefix_gpa);
                if (writes > 1) try std.testing.expect(prefix.nodes.items.len > 4096);
                var result = try prefix.then(composition_gpa, &suffix);
                errdefer result.deinit(composition_gpa);
                try std.testing.expect(prefix.nodes.items.ptr != result.nodes.items.ptr);
                try std.testing.expect(result.nodes.items.len <= prefix.nodes.items.len);
                try std.testing.expectEqual(prefix.ports.ptr, result.ports.ptr);
                const interface_bytes = prefix.ports.len * @sizeOf(Property) + @sizeOf(EffectSummary.InterfaceOwner);
                break :blk .{ result, interface_bytes };
            };
            defer composed.deinit(composition_gpa);
            try std.testing.expectEqual(retained_bytes, prefix_alloc.allocated_bytes - prefix_alloc.freed_bytes);

            var mapping: [128]u32 = undefined;
            for (&mapping, 0..) |*port, index| port.* = @intCast(index);
            var output: [128]bool = undefined;
            const input = [_]bool{false} ** 128;
            try std.testing.expect(composed.apply(&mapping, &input, &output) != null);
            mapping[127] = 0;
            try std.testing.expectEqual(null, composed.apply(&mapping, &input, &output));
        }
        try std.testing.expectEqual(prefix_alloc.allocated_bytes, prefix_alloc.freed_bytes);
        try std.testing.expectEqual(composition_alloc.allocated_bytes, composition_alloc.freed_bytes);
    }
}

test "sparse compositional graph preserves effects across a write on an independent property" {
    const allocator = std.testing.allocator;
    const a: Property = .{ .region = 1, .kind = .occupancy };
    const b: Property = .{ .region = 2, .kind = .occupancy };
    const authority: Property = .{ .region = 1, .kind = .authority };
    const ports = [_]Property{ a, b, authority };

    var write: InstructionList = .{};
    defer write.deinit(allocator);
    try write.emit(allocator, a, .{ .set = true });
    try write.emit(allocator, authority, .{ .set = true });
    var prefix = try EffectSummary.publish(allocator, &write, &ports);
    defer prefix.deinit(allocator);

    var revoke: InstructionList = .{};
    defer revoke.deinit(allocator);
    try revoke.emit(allocator, authority, .{ .set = false });
    var suffix = try EffectSummary.publish(allocator, &revoke, &ports);
    defer suffix.deinit(allocator);
    var result = try prefix.then(allocator, &suffix);
    defer result.deinit(allocator);
    try std.testing.expect(prefix.nodes.items.ptr != result.nodes.items.ptr);
    try std.testing.expectEqual(EffectSummary.Id.no, result.outputs.items[2]);
    for ([_][3]u32{ .{ 0, 0, 0 }, .{ 0, 1, 0 } }) |mapping| {
        var output: [3]bool = undefined;
        try std.testing.expectEqual(null, result.apply(&mapping, &.{ false, false, false }, &output));
        try std.testing.expectEqual([3]bool{ true, mapping[1] == 0, false }, output);
    }

    // Without an earlier write to authority, its entry term dies.
    write.operations.items.len -= 1;
    var with_dead_root = try EffectSummary.publish(allocator, &write, &ports);
    defer with_dead_root.deinit(allocator);
    var packed_result = try with_dead_root.then(allocator, &suffix);
    defer packed_result.deinit(allocator);
    try std.testing.expectEqual(with_dead_root.nodes.items.len - 1, packed_result.nodes.items.len);
}

test "sparse compositional graph certifies stable powers by their published roots" {
    const allocator = std.testing.allocator;
    const a: Property = .{ .region = 1, .kind = .occupancy };
    const b: Property = .{ .region = 2, .kind = .occupancy };
    const ports = [_]Property{ a, b };
    var block: InstructionList = .{};
    defer block.deinit(allocator);
    try block.emit(allocator, a, .{ .require = true });
    try block.emit(allocator, b, .{ .set = true });
    var body = try EffectSummary.publish(allocator, &block, &ports);
    defer body.deinit(allocator);
    var squared = try body.then(allocator, &body);
    defer squared.deinit(allocator);
    var cubed = try squared.then(allocator, &body);
    defer cubed.deinit(allocator);
    try std.testing.expect(try body.sameEffect(allocator, &squared));
    try std.testing.expect(try squared.sameEffect(allocator, &cubed));

    block.operations.items[0].diagnostic = @enumFromInt(17);
    var different = try EffectSummary.publish(allocator, &block, &ports);
    defer different.deinit(allocator);
    var different_squared = try different.then(allocator, &different);
    defer different_squared.deinit(allocator);
    try std.testing.expect(!try squared.sameEffect(allocator, &different_squared));
}

test "sparse compositional graph retains failures reached only after another iteration" {
    const allocator = std.testing.allocator;
    const a: Property = .{ .region = 1, .kind = .occupancy };
    const b: Property = .{ .region = 2, .kind = .occupancy };
    const ports = [_]Property{ a, b };
    var block: InstructionList = .{};
    defer block.deinit(allocator);
    try block.emit(allocator, a, .{ .require = true });
    try block.emit(allocator, b, .{ .set = false });
    var body = try EffectSummary.publish(allocator, &block, &ports);
    defer body.deinit(allocator);
    var twice = try body.then(allocator, &body);
    defer twice.deinit(allocator);
    try std.testing.expect(!try body.sameEffect(allocator, &twice));
    var three_times = try twice.then(allocator, &body);
    defer three_times.deinit(allocator);
    try std.testing.expect(try twice.sameEffect(allocator, &three_times));

    var empty: InstructionList = .{};
    var identity = try EffectSummary.publish(allocator, &empty, &ports);
    defer identity.deinit(allocator);
    try std.testing.expect(!try EffectSummary.coversIterations(allocator, &.{&body}, &.{ &identity, &body }));
    try std.testing.expect(try EffectSummary.coversIterations(allocator, &.{&body}, &.{ &identity, &body, &twice }));

    for ([_][2]u32{ .{ 0, 0 }, .{ 0, 1 } }) |mapping| {
        var output: [2]bool = undefined;
        try std.testing.expectEqual(null, body.apply(&mapping, &.{ true, true }, &output));
        const expected: ?DiagnosticId = if (mapping[1] == 0) @enumFromInt(0) else null;
        try std.testing.expectEqual(expected, twice.apply(&mapping, &.{ true, true }, &output));
        if (expected == null) try std.testing.expectEqual([2]bool{ true, false }, output);
        try std.testing.expectEqual(expected, three_times.apply(&mapping, &.{ true, true }, &output));
        if (expected == null) try std.testing.expectEqual([2]bool{ true, false }, output);
    }
}

test "sparse compositional graph distinguishes periodic powers from stabilization" {
    const allocator = std.testing.allocator;
    const a: Property = .{ .region = 1, .kind = .occupancy };
    const b: Property = .{ .region = 2, .kind = .authority };
    const temporary: Property = .{ .region = 3, .kind = .observation };
    const ports = [_]Property{ a, b, temporary };
    var block: InstructionList = .{};
    defer block.deinit(allocator);
    try block.emitFrom(allocator, temporary, a, .copy);
    try block.emitFrom(allocator, a, b, .copy);
    try block.emitFrom(allocator, b, temporary, .copy);
    var body = try EffectSummary.publish(allocator, &block, &ports);
    defer body.deinit(allocator);
    var twice = try body.then(allocator, &body);
    defer twice.deinit(allocator);
    var three_times = try twice.then(allocator, &body);
    defer three_times.deinit(allocator);
    try std.testing.expect(!try body.sameEffect(allocator, &twice));
    try std.testing.expect(try body.sameEffect(allocator, &three_times));
    var empty: InstructionList = .{};
    var identity = try EffectSummary.publish(allocator, &empty, &ports);
    defer identity.deinit(allocator);
    try std.testing.expect(!try EffectSummary.coversIterations(allocator, &.{&body}, &.{ &identity, &body }));
    try std.testing.expect(try EffectSummary.coversIterations(allocator, &.{&body}, &.{ &identity, &body, &twice }));

    var inferred = try EffectSummary.closeIterations(allocator, &ports, &.{&body});
    defer inferred.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 3), inferred.effects.items.len);
    var divergent = try body.repeatForever(allocator);
    defer divergent.deinit(allocator);
    try std.testing.expect(divergent.alwaysDisabled());
    var output: [3]bool = undefined;
    try std.testing.expectEqual(null, twice.apply(&.{ 0, 1, 2 }, &.{ true, false, false }, &output));
    try std.testing.expectEqual([3]bool{ true, false, false }, output);
    try std.testing.expectEqual(null, three_times.apply(&.{ 0, 1, 2 }, &.{ true, false, false }, &output));
    try std.testing.expectEqual([3]bool{ false, true, true }, output);
}

test "sparse compositional graph closure covers interactions between loop arms" {
    const allocator = std.testing.allocator;
    const port: Property = .{ .region = 1, .kind = .occupancy };
    var block: InstructionList = .{};
    defer block.deinit(allocator);
    var identity = try EffectSummary.publish(allocator, &block, &.{port});
    defer identity.deinit(allocator);
    try block.emit(allocator, port, .{ .set = false });
    var clear = try EffectSummary.publish(allocator, &block, &.{port});
    defer clear.deinit(allocator);

    var reader: InstructionList = .{};
    defer reader.deinit(allocator);
    try reader.emit(allocator, port, .{ .require = true });
    reader.operations.items[0].diagnostic = @enumFromInt(17);
    var read = try EffectSummary.publish(allocator, &reader, &.{port});
    defer read.deinit(allocator);

    try std.testing.expect(try EffectSummary.coversIterations(allocator, &.{&clear}, &.{ &identity, &clear }));
    try std.testing.expect(try EffectSummary.coversIterations(allocator, &.{&read}, &.{ &identity, &read }));
    const arms = [_]*const EffectSummary{ &clear, &read };
    try std.testing.expect(!try EffectSummary.coversIterations(allocator, &arms, &.{ &identity, &clear, &read }));

    var read_clear = try read.then(allocator, &clear);
    defer read_clear.deinit(allocator);
    var clear_read = try clear.then(allocator, &read);
    defer clear_read.deinit(allocator);
    var read_clear_read = try read_clear.then(allocator, &read);
    defer read_clear_read.deinit(allocator);
    try std.testing.expect(try clear_read.sameEffect(allocator, &read_clear_read));
    try std.testing.expectEqual(@as(usize, 2), read_clear_read.nodes.items.len);
    const closure = [_]*const EffectSummary{ &identity, &clear, &read, &read_clear, &clear_read };
    try std.testing.expect(try EffectSummary.coversIterations(allocator, &arms, &closure));

    var output: [1]bool = undefined;
    try std.testing.expectEqual(null, read_clear.apply(&.{0}, &.{true}, &output));
    try std.testing.expectEqual([1]bool{false}, output);
    try std.testing.expectEqual(@as(?DiagnosticId, @enumFromInt(17)), clear_read.apply(&.{0}, &.{true}, &output));
}

// Exhaustive reference key for small Boolean interfaces. Enumerate
// concrete region assignments and consistent values for each kind.
fn aliasEffectOracleKey(comptime width: usize, effect: *const EffectSummary) [std.math.pow(usize, width, width) * (@as(usize, 1) << width)]u64 {
    comptime std.debug.assert(width > 0 and width < 32);
    std.debug.assert(effect.ports.len == width);
    var key: [std.math.pow(usize, width, width) * (@as(usize, 1) << width)]u64 = undefined;
    for (0..std.math.pow(usize, width, width)) |assignment| {
        var mapping: [width]u32 = undefined;
        var digits = assignment;
        for (&mapping) |*region| {
            region.* = @intCast(digits % width);
            digits /= width;
        }
        for (0..(@as(usize, 1) << width)) |bits| {
            var input: [width]bool = undefined;
            for (&input, 0..) |*value, port| {
                var representative = port;
                for (0..port) |previous| {
                    if (mapping[previous] == mapping[port] and effect.ports[previous].kind == effect.ports[port].kind) {
                        representative = previous;
                        break;
                    }
                }
                value.* = bits & (@as(usize, 1) << @intCast(representative)) != 0;
            }
            var output: [width]bool = undefined;
            const outcome: u64 = if (effect.apply(&mapping, &input, &output)) |diagnostic|
                (@as(u64, 1) << 32) | @intFromEnum(diagnostic)
            else pack: {
                var packed_output: u64 = 0;
                for (output, 0..) |value, port|
                    packed_output |= @as(u64, @intFromBool(value)) << @intCast(port);
                break :pack packed_output;
            };
            key[assignment * (@as(usize, 1) << width) + bits] = outcome;
        }
    }
    return key;
}

test "sparse compositional graph infers a finite semantic closure for small interfaces" {
    const allocator = std.testing.allocator;
    const port: Property = .{ .region = 1, .kind = .occupancy };
    var block: InstructionList = .{};
    defer block.deinit(allocator);
    var effects: std.ArrayList(EffectSummary) = .empty;
    defer {
        for (effects.items) |*effect| effect.deinit(allocator);
        effects.deinit(allocator);
    }
    try effects.ensureUnusedCapacity(allocator, 1);
    effects.appendAssumeCapacity(try EffectSummary.publish(allocator, &block, &.{port}));

    try block.emit(allocator, port, .{ .set = false });
    var clear = try EffectSummary.publish(allocator, &block, &.{port});
    defer clear.deinit(allocator);

    var reader: InstructionList = .{};
    defer reader.deinit(allocator);
    try reader.emit(allocator, port, .{ .require = true });
    reader.operations.items[0].diagnostic = @enumFromInt(17);
    var read = try EffectSummary.publish(allocator, &reader, &.{port});
    defer read.deinit(allocator);

    var seen: std.AutoHashMapUnmanaged([2]u64, void) = .empty;
    defer seen.deinit(allocator);
    try seen.put(allocator, aliasEffectOracleKey(1, &effects.items[0]), {});
    var head: usize = 0;
    while (head < effects.items.len) : (head += 1) {
        for ([_]*const EffectSummary{ &clear, &read }) |arm| {
            try effects.ensureUnusedCapacity(allocator, 1);
            var next = try effects.items[head].then(allocator, arm);
            errdefer next.deinit(allocator);
            const entry = try seen.getOrPut(allocator, aliasEffectOracleKey(1, &next));
            if (entry.found_existing) {
                next.deinit(allocator);
            } else {
                effects.appendAssumeCapacity(next);
            }
        }
    }
    // A check followed by a clear and another check always fails
    // with the same diagnostic as clearing and then checking.
    var symbolic = try EffectSummary.closeIterations(allocator, &.{port}, &.{ &clear, &read });
    defer symbolic.deinit(allocator);
    try std.testing.expectEqual(seen.count(), symbolic.effects.items.len);
    for (symbolic.effects.items) |*effect|
        try std.testing.expect(seen.contains(aliasEffectOracleKey(1, effect)));

    try std.testing.expectEqual(@as(usize, 5), effects.items.len);
    try std.testing.expect(seen.contains(.{ 0, 0 }));
    const failure: u64 = (@as(u64, 1) << 32) | 17;
    try std.testing.expect(seen.contains(.{ failure, failure }));
}

test "sparse compositional graph retains only root fingerprints after hashing" {
    const allocator = std.testing.allocator;
    const a: Property = .{ .region = 1, .kind = .occupancy };
    const b: Property = .{ .region = 2, .kind = .occupancy };
    var ports: [130]Property = undefined;
    ports[0..2].* = .{ a, b };
    for (ports[2..], 3..) |*port, region| port.* = .{ .region = @intCast(region), .kind = .occupancy };
    var tracked = std.testing.FailingAllocator.init(allocator, .{});
    const gpa = tracked.allocator();
    var block: InstructionList = .{};
    defer block.deinit(allocator);
    try block.emit(allocator, a, .{ .set = true });
    {
        var prefix = try EffectSummary.publish(gpa, &block, &ports);
        defer prefix.deinit(gpa);
        var check: InstructionList = .{};
        defer check.deinit(allocator);
        try check.emit(allocator, b, .{ .require = true });
        var suffix = try EffectSummary.publish(allocator, &check, &ports);
        defer suffix.deinit(allocator);
        var result = try prefix.then(allocator, &suffix);
        defer result.deinit(allocator);

        const retained = tracked.allocated_bytes - tracked.freed_bytes;
        try std.testing.expect(prefix.nodes.items.len > 64);
        const before_hash = tracked.allocated_bytes;
        const fingerprint = try prefix.rootHash();
        try std.testing.expectEqual(prefix.nodes.items.len * @sizeOf(u64), tracked.allocated_bytes - before_hash);
        _ = try result.rootHash();
        try std.testing.expectEqual(retained, tracked.allocated_bytes - tracked.freed_bytes);
        const after_hash = tracked.allocated_bytes;
        try std.testing.expectEqual(fingerprint, try prefix.rootHash());
        try std.testing.expectEqual(after_hash, tracked.allocated_bytes);
    }
    try std.testing.expectEqual(tracked.allocated_bytes, tracked.freed_bytes);
}

test "sparse compositional graph closure measures the cost of framed ports" {
    const allocator = std.testing.allocator;
    var ports: [1025]Property = undefined;
    ports[0] = .{ .region = 0, .kind = .authority };
    for (ports[1..], 1..) |*port, index|
        port.* = .{ .region = @intCast(index), .kind = .occupancy };

    var clear_block: InstructionList = .{};
    defer clear_block.deinit(allocator);
    try clear_block.emit(allocator, ports[0], .{ .set = false });
    var read_block: InstructionList = .{};
    defer read_block.deinit(allocator);
    try read_block.emit(allocator, ports[0], .{ .require = true });

    const blocks = [_]*const InstructionList{ &clear_block, &read_block };
    const projected = try EffectSummary.projectLoopPorts(allocator, &ports, &blocks);
    defer allocator.free(projected);
    try std.testing.expectEqualSlices(Property, ports[0..1], projected);

    // An unmentioned authority port may alias the write and cannot be framed.
    ports[1].kind = .authority;
    const may_alias = try EffectSummary.projectLoopPorts(allocator, &ports, &blocks);
    defer allocator.free(may_alias);
    try std.testing.expectEqualSlices(Property, ports[0..2], may_alias);
    ports[1].kind = .occupancy;

    var traffic: [2]usize = undefined;
    var retained: [2]usize = undefined;
    for ([_]usize{ 1, ports.len }, &traffic, &retained) |width, *allocated, *live| {
        var clear = try EffectSummary.publish(allocator, &clear_block, ports[0..width]);
        defer clear.deinit(allocator);
        var read = try EffectSummary.publish(allocator, &read_block, ports[0..width]);
        defer read.deinit(allocator);
        var tracking = std.testing.FailingAllocator.init(allocator, .{});
        const gpa = tracking.allocator();
        {
            var closure = try EffectSummary.closeIterations(gpa, ports[0..width], &.{ &clear, &read });
            defer closure.deinit(gpa);
            try std.testing.expectEqual(@as(usize, 5), closure.effects.items.len);
            allocated.* = tracking.allocated_bytes;
            live.* = tracking.allocated_bytes - tracking.freed_bytes;
        }
        try std.testing.expectEqual(tracking.allocated_bytes, tracking.freed_bytes);
    }
    var projected_alloc = std.testing.FailingAllocator.init(allocator, .{});
    const projected_gpa = projected_alloc.allocator();
    var clear = try EffectSummary.publish(allocator, &clear_block, projected);
    defer clear.deinit(allocator);
    var read = try EffectSummary.publish(allocator, &read_block, projected);
    defer read.deinit(allocator);
    var closure = try EffectSummary.closeIterations(projected_gpa, projected, &.{ &clear, &read });
    defer closure.deinit(projected_gpa);
    try std.testing.expectEqual(@as(usize, 5), closure.effects.items.len);
    try std.testing.expectEqual(traffic[0], projected_alloc.allocated_bytes);
    try std.testing.expectEqual(retained[0], projected_alloc.allocated_bytes - projected_alloc.freed_bytes);

    for (traffic, retained) |allocated, live|
        try std.testing.expect(live <= allocated);
}

test "sparse compositional graph projected block closure agrees with the full interface" {
    const allocator = std.testing.allocator;
    const a: Property = .{ .region = 1, .kind = .occupancy };
    const b: Property = .{ .region = 2, .kind = .occupancy };
    const framed: Property = .{ .region = 3, .kind = .authority };
    const ports = [_]Property{ a, framed, b };

    var block: InstructionList = .{};
    defer block.deinit(allocator);
    try block.emit(allocator, a, .{ .require = true });
    try block.emit(allocator, b, .{ .set = false });
    var arm = try EffectSummary.publish(allocator, &block, &ports);
    defer arm.deinit(allocator);
    var full = try EffectSummary.closeIterations(allocator, &ports, &.{&arm});
    defer full.deinit(allocator);
    var projected = try EffectSummary.closeBlocks(allocator, &ports, &.{&block});
    defer projected.deinit(allocator);

    try std.testing.expectEqual(full.effects.items.len, projected.effects.items.len);
    for (full.effects.items, projected.effects.items) |*dense, *sparse| {
        try std.testing.expectEqualSlices(Property, &.{ a, b }, sparse.ports);
        for ([_][2]u32{ .{ 0, 0 }, .{ 0, 1 } }) |mapping| {
            for (0..8) |bits| {
                const values = [2]bool{ bits & 1 != 0, bits & 2 != 0 };
                const framed_value = bits & 4 != 0;
                const input = [2]bool{ values[mapping[0]], values[mapping[1]] };
                var dense_output: [3]bool = undefined;
                var sparse_output: [2]bool = undefined;
                const expected = dense.apply(
                    &.{ mapping[0], 0, mapping[1] },
                    &.{ input[0], framed_value, input[1] },
                    &dense_output,
                );
                try std.testing.expectEqual(expected, sparse.apply(&mapping, &input, &sparse_output));
                if (expected == null)
                    try std.testing.expectEqual(dense_output, [3]bool{ sparse_output[0], framed_value, sparse_output[1] });
            }
        }
    }
}

test "sparse compositional graph scopes fresh leaves by composition operand" {
    const allocator = std.testing.allocator;
    const generation: Property = .{ .region = 1, .kind = .generation };
    const snapshot: Property = .{ .region = 2, .kind = .generation };
    const ports = [_]Property{ generation, snapshot };
    var renew: InstructionList = .{};
    defer renew.deinit(allocator);
    try renew.emit(allocator, generation, .fresh);
    var save: InstructionList = .{};
    defer save.deinit(allocator);
    try save.emitFrom(allocator, snapshot, generation, .copy);
    var fresh = try EffectSummary.publish(allocator, &renew, &ports);
    defer fresh.deinit(allocator);
    var capture = try EffectSummary.publish(allocator, &save, &ports);
    defer capture.deinit(allocator);
    var captured = try fresh.then(allocator, &capture);
    defer captured.deinit(allocator);
    var replaced = try captured.then(allocator, &fresh);
    defer replaced.deinit(allocator);

    const distinct = [2]u32{ 0, 1 };
    const aliased = [2]u32{ 0, 0 };
    try std.testing.expectEqualDeep(
        captured.resolveLeaf(captured.outputs.items[0], &distinct, null),
        captured.resolveLeaf(captured.outputs.items[1], &distinct, null),
    );
    try std.testing.expect(replaced.resolveLeaf(replaced.outputs.items[0], &distinct, null).fresh !=
        replaced.resolveLeaf(replaced.outputs.items[1], &distinct, null).fresh);
    try std.testing.expectEqualDeep(
        replaced.resolveLeaf(replaced.outputs.items[0], &aliased, null),
        replaced.resolveLeaf(replaced.outputs.items[1], &aliased, null),
    );
}

test "sparse compositional graph reduces definite generation comparisons" {
    const allocator = std.testing.allocator;
    const generation: Property = .{ .region = 1, .kind = .generation };
    const snapshot: Property = .{ .region = 2, .kind = .generation };
    const ports = [_]Property{ generation, snapshot };
    var block: InstructionList = .{};
    defer block.deinit(allocator);
    try block.emitOperands(allocator, generation, generation, snapshot, .{ .require_identity = true });
    var check = try EffectSummary.publish(allocator, &block, &ports);
    defer check.deinit(allocator);
    try std.testing.expect(check.checks.items[0].other != null);
    try block.emit(allocator, generation, .fresh);
    try block.emitFrom(allocator, snapshot, generation, .copy);
    var capture = try EffectSummary.publish(allocator, &block, &ports);
    defer capture.deinit(allocator);
    var valid = try capture.then(allocator, &check);
    defer valid.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 3), valid.checks.items.len);
    try std.testing.expect(valid.checks.items[0].other != null);
    for (valid.checks.items[1..], 0..) |root, port| {
        try std.testing.expectEqual(.invalidate, root.use);
        try std.testing.expectEqual(port, valid.nodes.items[@intFromEnum(root.operand)].storage_identity);
    }

    // Independent fresh writes cannot be simplified before aliasing
    // is resolved: the second write may also replace the first.
    var renew: InstructionList = .{};
    defer renew.deinit(allocator);
    try renew.emit(allocator, generation, .fresh);
    var fresh = try EffectSummary.publish(allocator, &renew, &ports);
    defer fresh.deinit(allocator);
    var renewed = try valid.then(allocator, &fresh);
    defer renewed.deinit(allocator);
    var residual = try renewed.then(allocator, &check);
    defer residual.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 4), residual.checks.items.len);
    try std.testing.expectEqual(.predicate, residual.checks.getLast().use);
    var builder: EffectSummary.Builder = .{};
    defer builder.effect.deinit(allocator);
    defer builder.interned.deinit(allocator);
    defer builder.uses.deinit(allocator);
    try builder.effect.nodes.appendSlice(allocator, &.{ .{ .constant = false }, .{ .constant = true } });
    const first_name = try builder.fresh(allocator);
    const second_name = try builder.fresh(allocator);
    try std.testing.expect(!try builder.recordCheck(allocator, .{
        .operand = first_name,
        .other = second_name,
        .expected = true,
        .origin = @enumFromInt(17),
    }));
    _ = try builder.seal(allocator);
    try std.testing.expectEqual(@as(usize, 2), builder.effect.nodes.items.len);
    try std.testing.expectEqual(@as(?DiagnosticId, @enumFromInt(17)), builder.effect.apply(&.{}, &.{}, &.{}));

    const last = residual.checks.getLast();
    try std.testing.expect(last.other == null);
    try std.testing.expect(residual.evaluate(last.operand, &.{ 0, 0 }, &.{ false, false }));
    try std.testing.expect(!residual.evaluate(last.operand, &.{ 0, 1 }, &.{ false, false }));
}

test "sparse compositional graph evaluates mixed diagnostics in temporal order" {
    const allocator = std.testing.allocator;
    const occupancy: Property = .{ .region = 1, .kind = .occupancy };
    const generation: Property = .{ .region = 1, .kind = .generation };
    const snapshot: Property = .{ .region = 2, .kind = .generation };
    const ports = [_]Property{ occupancy, generation, snapshot };
    var block: InstructionList = .{};
    defer block.deinit(allocator);
    try block.emit(allocator, occupancy, .{ .require = true });
    try block.emit(allocator, generation, .fresh);
    try block.emitOperands(allocator, generation, generation, snapshot, .{ .require_identity = true });
    var effect = try EffectSummary.publish(allocator, &block, &ports);
    defer effect.deinit(allocator);

    const previous: EffectSummary.Value = .{ .generation = .{ .invocation = 0, .name = 0 } };
    var input = [3]EffectSummary.Value{ .{ .boolean = false }, previous, previous };
    var output: [3]EffectSummary.Value = undefined;
    const distinct = [3]u32{ 0, 0, 1 };
    const aliased = [3]u32{ 0, 0, 0 };
    try std.testing.expectEqual(@as(?DiagnosticId, @enumFromInt(0)), effect.applyValues(&distinct, &input, &output, 1));
    input[0] = .{ .boolean = true };
    try std.testing.expectEqual(@as(?DiagnosticId, @enumFromInt(2)), effect.applyValues(&distinct, &input, &output, 1));
    try std.testing.expectEqual(null, effect.applyValues(&aliased, &input, &output, 1));
    try std.testing.expect(output[0].boolean);
    try std.testing.expectEqualDeep(output[1], output[2]);
    try std.testing.expectEqual(@as(u64, 1), output[1].generation.invocation);
}

test "sparse compositional graph compares fresh names by a single bijection" {
    const allocator = std.testing.allocator;
    const generation: Property = .{ .region = 1, .kind = .generation };
    var block: InstructionList = .{};
    defer block.deinit(allocator);
    try block.emit(allocator, generation, .fresh);
    var first = try EffectSummary.publish(allocator, &block, &.{generation});
    defer first.deinit(allocator);
    try block.emit(allocator, generation, .fresh);
    var second = try EffectSummary.publish(allocator, &block, &.{generation});
    defer second.deinit(allocator);
    try std.testing.expect(first.nodes.items[@intFromEnum(first.outputs.items[0])].fresh !=
        second.nodes.items[@intFromEnum(second.outputs.items[0])].fresh);
    try std.testing.expectEqual(try first.rootHash(), try second.rootHash());
    try std.testing.expect(try first.sameEffect(allocator, &second));

    // The first root is shared physically, but still fixes the
    // mapping of its fresh name for the second root.
    const nodes = [_]EffectSummary.Node{
        .{ .constant = false }, .{ .constant = true }, .{ .fresh = 0 }, .{ .fresh = 1 },
    };
    var shared_roots = [_]EffectSummary.Id{ @enumFromInt(2), @enumFromInt(2) };
    var distinct_roots = [_]EffectSummary.Id{ @enumFromInt(2), @enumFromInt(3) };
    var pool = nodes;
    const ports = [_]Property{ generation, .{ .region = 2, .kind = .generation } };
    const shared: EffectSummary = .{
        .ports = &ports,
        .nodes = .fromOwnedSlice(&pool),
        .outputs = .fromOwnedSlice(&shared_roots),
        .boolean_interface = false,
    };
    var distinct = shared;
    distinct.outputs = .fromOwnedSlice(&distinct_roots);
    try std.testing.expect(!try shared.sameEffect(allocator, &distinct));
    try std.testing.expect(!try distinct.sameEffect(allocator, &shared));
}

test "sparse compositional graph closes mixed effects with bounded fresh names" {
    const allocator = std.testing.allocator;
    const occupancy: Property = .{ .region = 1, .kind = .occupancy };
    const generation: Property = .{ .region = 1, .kind = .generation };
    const snapshot: Property = .{ .region = 2, .kind = .generation };
    const ports = [_]Property{ occupancy, generation, snapshot };
    var block: InstructionList = .{};
    defer block.deinit(allocator);
    try block.emit(allocator, occupancy, .{ .require = true });
    try block.emit(allocator, generation, .fresh);
    try block.emitOperands(allocator, generation, generation, snapshot, .{ .require_identity = true });
    var closure = try EffectSummary.closeBlocks(allocator, &ports, &.{&block});
    defer closure.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), closure.effects.items.len);
    const repeated = &closure.effects.items[1];

    var body = try EffectSummary.publish(allocator, &block, &ports);
    defer body.deinit(allocator);
    const entry_generation: EffectSummary.Value = .{ .generation = .{ .invocation = 0, .name = 0 } };
    for ([_][3]u32{ .{ 0, 0, 0 }, .{ 0, 0, 1 } }) |mapping| {
        for ([_]bool{ false, true }) |occupied| {
            const input = [3]EffectSummary.Value{ .{ .boolean = occupied }, entry_generation, entry_generation };
            var output: [3]EffectSummary.Value = undefined;
            var expected: ?DiagnosticId = null;
            var current = input;
            for (1..5) |invocation| {
                var next: [3]EffectSummary.Value = undefined;
                expected = body.applyValues(&mapping, &current, &next, invocation);
                if (expected != null) break;
                current = next;
            }
            try std.testing.expectEqual(expected, repeated.applyValues(&mapping, &input, &output, 4));
            if (expected == null) try std.testing.expectEqualDeep(current, output);
        }
    }

    var unchecked: InstructionList = .{};
    defer unchecked.deinit(allocator);
    try unchecked.emitOperands(allocator, generation, generation, snapshot, .{ .require_identity = true });
    var entry_closure = try EffectSummary.closeBlocks(allocator, &ports, &.{&unchecked});
    defer entry_closure.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), entry_closure.effects.items.len);
    const entry_check = &entry_closure.effects.items[1];
    try std.testing.expectEqual(@as(usize, 1), entry_check.checks.items.len);
    const different: EffectSummary.Value = .{ .generation = .{ .invocation = 0, .name = 1 } };
    var output: [2]EffectSummary.Value = undefined;
    try std.testing.expectEqual(@as(?DiagnosticId, @enumFromInt(0)), entry_check.applyValues(
        &.{ 0, 1 },
        &[_]EffectSummary.Value{ entry_generation, different },
        &output,
        1,
    ));
    try std.testing.expectEqual(null, entry_check.applyValues(
        &.{ 0, 1 },
        &[_]EffectSummary.Value{ entry_generation, entry_generation },
        &output,
        1,
    ));
}

test "sparse compositional graph reduces nested generation comparisons with consistent aliasing" {
    const allocator = std.testing.allocator;
    const generation: Property = .{ .region = 1, .kind = .generation };
    const snapshot: Property = .{ .region = 2, .kind = .generation };
    const other: Property = .{ .region = 3, .kind = .generation };
    const ports = [_]Property{ generation, snapshot, other };
    for ([_]usize{ 0, 2 }) |compared| {
        var block: InstructionList = .{};
        defer block.deinit(allocator);
        try block.emit(allocator, other, .fresh);
        try block.emit(allocator, generation, .fresh);
        try block.emitOperands(allocator, ports[compared], ports[compared], snapshot, .{ .require_identity = true });
        var effect = try EffectSummary.publish(allocator, &block, &ports);
        defer effect.deinit(allocator);
        try std.testing.expectEqual(@as(usize, 3), effect.checks.items.len);
        for (effect.checks.items[0..2]) |root| try std.testing.expectEqual(.invalidate, root.use);
        try std.testing.expectEqual(.predicate, effect.checks.items[2].use);
        try std.testing.expect(effect.checks.items[2].other == null);
        const original: EffectSummary.Value = .{ .generation = .{ .invocation = 0, .name = 0 } };
        const input = [_]EffectSummary.Value{original} ** 3;
        const partitions = [_][3]u32{
            .{ 0, 0, 0 }, .{ 0, 0, 1 }, .{ 0, 1, 0 }, .{ 0, 1, 1 }, .{ 0, 1, 2 },
        };
        for (partitions) |mapping| {
            var storage = input;
            storage[mapping[2]] = .{ .generation = .{ .invocation = 1, .name = 0 } };
            storage[mapping[0]] = .{ .generation = .{ .invocation = 1, .name = 1 } };
            const expected: ?DiagnosticId = if (std.meta.eql(storage[mapping[compared]], storage[mapping[1]]))
                null
            else
                @enumFromInt(2);
            var output: [3]EffectSummary.Value = undefined;
            try std.testing.expectEqual(expected, effect.applyValues(&mapping, &input, &output, 1));
        }
    }
}

test "sparse compositional graph closes residual checks modulo local fresh names" {
    const allocator = std.testing.allocator;
    const a: Property = .{ .region = 1, .kind = .generation };
    const b: Property = .{ .region = 2, .kind = .generation };
    const renewed: Property = .{ .region = 3, .kind = .generation };
    const ports = [_]Property{ a, b, renewed };
    var block: InstructionList = .{};
    defer block.deinit(allocator);
    try block.emit(allocator, renewed, .fresh);
    try block.emitOperands(allocator, a, a, b, .{ .require_identity = true });
    var body = try EffectSummary.publish(allocator, &block, &ports);
    defer body.deinit(allocator);
    try std.testing.expectEqual(.invalidate, body.checks.items[0].use);
    try std.testing.expect(body.checks.items[1].other != null);
    var twice = try body.then(allocator, &body);
    defer twice.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), twice.checks.items.len);
    try std.testing.expectEqual(.invalidate, twice.checks.items[0].use);
    try std.testing.expect(twice.checks.items[1].other != null);
    var closure = try EffectSummary.closeIterations(allocator, &ports, &.{&body});
    defer closure.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 3), closure.effects.items.len);
    try std.testing.expect(try twice.sameEffect(allocator, &closure.effects.items[2]));
    const partitions = [_][3]u32{
        .{ 0, 0, 0 }, .{ 0, 0, 1 }, .{ 0, 1, 0 }, .{ 0, 1, 1 }, .{ 0, 1, 2 },
    };
    for (partitions) |mapping| {
        for (0..8) |bits| {
            var storage: [3]EffectSummary.Value = undefined;
            for (&storage, 0..) |*cell, index|
                cell.* = .{ .generation = .{ .invocation = 0, .name = (bits >> @intCast(index)) & 1 } };
            const input = [3]EffectSummary.Value{ storage[mapping[0]], storage[mapping[1]], storage[mapping[2]] };
            var expected: ?DiagnosticId = null;
            for (1..5) |iteration| {
                storage[mapping[2]] = .{ .generation = .{ .invocation = iteration, .name = 0 } };
                if (!std.meta.eql(storage[mapping[0]], storage[mapping[1]])) {
                    expected = @enumFromInt(1);
                    break;
                }
            }
            var output: [3]EffectSummary.Value = undefined;
            try std.testing.expectEqual(expected, twice.applyValues(&mapping, &input, &output, 4));
            if (expected == null) {
                for (0..3) |left| for (0..left) |right| {
                    try std.testing.expectEqual(
                        std.meta.eql(storage[mapping[left]], storage[mapping[right]]),
                        std.meta.eql(output[left], output[right]),
                    );
                };
            }
        }
    }
}

test "sparse compositional graph indexes distinct generation obligations" {
    const allocator = std.testing.allocator;
    var builder: EffectSummary.Builder = .{};
    defer builder.effect.deinit(allocator);
    defer builder.interned.deinit(allocator);
    defer builder.uses.deinit(allocator);
    defer builder.identity_equality.deinit(allocator);
    defer builder.inequalities.deinit(allocator);
    defer builder.checked_predicates.deinit(allocator);
    defer builder.check_hashes.deinit(allocator);
    try builder.effect.nodes.appendSlice(allocator, &.{ .{ .constant = false }, .{ .constant = true } });
    const ports = try allocator.alloc(Property, 1025);
    builder.effect.ports = ports;
    for (ports, 0..) |*property, port|
        property.* = .{ .region = @intCast(port), .kind = .generation };
    const first = try builder.intern(allocator, .{ .input = 0 });
    for (1..1025) |port| {
        const second = try builder.intern(allocator, .{ .input = @intCast(port) });
        try std.testing.expect(try builder.recordCheck(allocator, .{
            .operand = first,
            .other = second,
            .expected = true,
            .origin = @enumFromInt(port),
        }));
    }
    try std.testing.expectEqual(@as(usize, 1024), builder.effect.checks.items.len);

    const other = builder.effect.checks.items[0].other.?;
    try std.testing.expect(try builder.recordCheck(allocator, .{
        .operand = other,
        .other = first,
        .expected = true,
        .origin = @enumFromInt(0),
    }));
    try std.testing.expectEqual(@as(usize, 1024), builder.effect.checks.items.len);
}

test "sparse compositional graph composes guarded control with ordered diagnostics" {
    const allocator = std.testing.allocator;
    const decision: Property = .{ .region = 1, .kind = .occupancy };
    const resource: Property = .{ .region = 2, .kind = .occupancy };
    const ports = [_]Property{ decision, resource };

    var block: InstructionList = .{};
    defer block.deinit(allocator);
    try block.emit(allocator, decision, .{ .require = true });
    try block.emit(allocator, resource, .{ .require = true });
    try block.emit(allocator, resource, .{ .set = false });
    var arm = try EffectSummary.publishBlock(allocator, &block, &ports, 0);
    defer arm.deinit(allocator);

    var output: [2]bool = undefined;
    const mapping = [2]u32{ 0, 1 };
    try std.testing.expectEqualDeep(EffectSummary.Outcome.disabled, arm.execute(&mapping, &[_]bool{ false, false }, &output, 0));
    try std.testing.expectEqualDeep(EffectSummary.Outcome{ .failure = @enumFromInt(1) }, arm.execute(&mapping, &[_]bool{ true, false }, &output, 0));
    try std.testing.expectEqualDeep(EffectSummary.Outcome.normal, arm.execute(&mapping, &[_]bool{ true, true }, &output, 0));

    var twice = try arm.then(allocator, &arm);
    defer twice.deinit(allocator);
    try std.testing.expectEqualDeep(EffectSummary.Outcome.disabled, twice.execute(&.{ 0, 0 }, &[_]bool{ true, true }, &output, 0));
    try std.testing.expectEqualDeep(EffectSummary.Outcome{ .failure = @enumFromInt(1) }, twice.execute(&mapping, &[_]bool{ true, true }, &output, 0));
}

test "sparse compositional graph composes a guarded loop closure with its exit" {
    const allocator = std.testing.allocator;
    const condition: Property = .{ .region = 1, .kind = .authority };
    const resource: Property = .{ .region = 2, .kind = .occupancy };
    const ports = [_]Property{ condition, resource };

    var block: InstructionList = .{};
    defer block.deinit(allocator);
    try block.emit(allocator, condition, .{ .require = true });
    try block.emit(allocator, resource, .{ .require = true });
    try block.emit(allocator, condition, .{ .set = false });
    var body = try EffectSummary.publishBlock(allocator, &block, &ports, 0);
    defer body.deinit(allocator);

    var exit_block: InstructionList = .{};
    defer exit_block.deinit(allocator);
    try exit_block.emit(allocator, condition, .{ .require = false });
    var exit = try EffectSummary.publishBlock(allocator, &exit_block, &ports, 0);
    defer exit.deinit(allocator);

    var identity = try EffectSummary.publish(allocator, &.{}, &ports);
    defer identity.deinit(allocator);
    const Edge = EffectSummary.FlowEdge;
    const edges = [_][]const Edge{
        &.{ .{ .target = 1, .effect = &body }, .{ .target = 2, .effect = &exit } },
        &.{.{ .target = 0, .effect = &identity }},
        &.{},
    };
    const invalid = [_][]const Edge{ edges[0], edges[1], edges[2], &.{.{ .target = 4, .effect = &identity }} };
    try std.testing.expectError(error.InvalidInterface, EffectSummary.closeFlow(allocator, &ports, &invalid, 0, 2));
    var loop = try EffectSummary.closeFlow(allocator, &ports, &edges, 0, 2);
    defer loop.deinit(allocator);

    for (0..4) |bits| {
        const input = [2]bool{ bits & 1 != 0, bits & 2 != 0 };
        const should_fail = input[0] and !input[1];
        var normal = false;
        var failure = false;
        for (loop.effects.items) |*effect| {
            var output: [2]bool = undefined;
            switch (effect.execute(&.{ 0, 1 }, &input, &output, 0)) {
                .disabled => {},
                .normal => {
                    normal = true;
                    try std.testing.expectEqual([2]bool{ false, input[1] }, output);
                },
                .failure => |origin| {
                    failure = true;
                    try std.testing.expectEqual(@as(DiagnosticId, @enumFromInt(1)), origin);
                },
            }
        }
        try std.testing.expectEqual(should_fail, failure);
        try std.testing.expectEqual(!should_fail, normal);
    }
}

test "sparse compositional graph composes correlated control alternatives" {
    const allocator = std.testing.allocator;
    const condition: Property = .{ .region = 2, .kind = .control };
    const stored: Property = .{ .region = 2, .kind = .occupancy };
    const ports = [_]Property{ condition, stored };

    var branches: [2]EffectSummary = undefined;
    var initialized: usize = 0;
    defer for (branches[0..initialized]) |*branch| branch.deinit(allocator);
    var successors: [2]EffectSummary = undefined;
    var initialized_successors: usize = 0;
    defer for (successors[0..initialized_successors]) |*successor| successor.deinit(allocator);
    for ([_]bool{ false, true }, &branches, &successors) |value, *branch, *successor| {
        var write: InstructionList = .{};
        defer write.deinit(allocator);
        try write.emit(allocator, condition, .{ .require = value });
        try write.emit(allocator, stored, .{ .set = value });
        branch.* = try EffectSummary.publishBlock(allocator, &write, &ports, 0);
        initialized += 1;

        var check: InstructionList = .{};
        defer check.deinit(allocator);
        try check.emit(allocator, stored, .{ .require = value });
        try check.emit(allocator, condition, .{ .require = value });
        successor.* = try EffectSummary.publishBlock(allocator, &check, &ports, 0);
        initialized_successors += 1;
    }
    const choice: EffectSummary.Closure = .{ .effects = .fromOwnedSlice(&branches) };
    var result = try choice.then(allocator, &.{ &successors[0], &successors[1] });
    defer result.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), result.effects.items.len);
    for (0..4) |bits| {
        const input = [2]bool{ bits & 1 != 0, bits & 2 != 0 };
        var outcomes: usize = 0;
        for (result.effects.items) |*effect| {
            var output: [2]bool = undefined;
            switch (effect.execute(&.{ 0, 0 }, &input, &output, 0)) {
                .disabled => {},
                .normal => {
                    outcomes += 1;
                    try std.testing.expectEqual([2]bool{ input[0], input[0] }, output);
                },
                .failure => return error.UnexpectedDiagnostic,
            }
        }
        try std.testing.expectEqual(@as(usize, 1), outcomes);
    }
}

test "sparse compositional graph skips contradicted successor guards without losing failures" {
    const allocator = std.testing.allocator;
    const port: Property = .{ .region = 1, .kind = .occupancy };
    var write: InstructionList = .{};
    defer write.deinit(allocator);
    try write.emit(allocator, port, .{ .set = false });
    var clear = try EffectSummary.publish(allocator, &write, &.{port});
    defer clear.deinit(allocator);
    var test_guard: InstructionList = .{};
    defer test_guard.deinit(allocator);
    try test_guard.emit(allocator, port, .{ .require = true });
    var guard = try EffectSummary.publishBlock(allocator, &test_guard, &.{port}, 0);
    defer guard.deinit(allocator);

    var no_alloc = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    var alternatives = [_]EffectSummary{clear};
    const choice: EffectSummary.Closure = .{ .effects = .fromOwnedSlice(&alternatives) };
    var excluded = try choice.then(no_alloc.allocator(), &.{&guard});
    defer excluded.deinit(no_alloc.allocator());
    try std.testing.expectEqual(@as(usize, 0), excluded.effects.items.len);

    var checked: InstructionList = .{};
    defer checked.deinit(allocator);
    try checked.emit(allocator, port, .{ .require = true });
    try checked.emit(allocator, port, .{ .set = false });
    var check_then_clear = try EffectSummary.publish(allocator, &checked, &.{port});
    defer check_then_clear.deinit(allocator);
    alternatives[0] = check_then_clear;
    var reachable = try choice.then(allocator, &.{&guard});
    defer reachable.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), reachable.effects.items.len);
    var output: [1]bool = undefined;
    try std.testing.expectEqualDeep(EffectSummary.Outcome{ .failure = @enumFromInt(0) }, reachable.effects.items[0].execute(
        &.{0},
        &[_]bool{false},
        &output,
        0,
    ));
    try std.testing.expectEqualDeep(EffectSummary.Outcome.disabled, reachable.effects.items[0].execute(
        &.{0},
        &[_]bool{true},
        &output,
        0,
    ));
    var no_successor = try choice.then(allocator, &.{});
    defer no_successor.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), no_successor.effects.items.len);
    try std.testing.expect(try reachable.effects.items[0].sameEffect(allocator, &no_successor.effects.items[0]));
}

test "sparse compositional graph removes covered failures while preserving divergent diagnostics" {
    const allocator = std.testing.allocator;
    const port: Property = .{ .region = 1, .kind = .occupancy };
    const ports = [_]Property{port};
    var instructions: InstructionList = .{};
    defer instructions.deinit(allocator);
    try instructions.emit(allocator, port, .{ .require = true });
    var check = try EffectSummary.publish(allocator, &instructions, &ports);
    defer check.deinit(allocator);
    var identity = try EffectSummary.publishIdentity(allocator, &ports);
    defer identity.deinit(allocator);
    var stop = try EffectSummary.disabledEffect(allocator, &ports);
    defer stop.deinit(allocator);
    const entry = [_]EffectSummary.FlowEdge{.{ .effect = &check, .target = 1 }};
    const successors = [_]EffectSummary.FlowEdge{
        .{ .effect = &stop, .target = 2 },
        .{ .effect = &identity, .target = 2 },
    };
    for ([_]usize{ 1, 2 }) |len| {
        var closure = try EffectSummary.closeFlow(allocator, &ports, &.{ &entry, successors[0..len], &.{} }, 0, 2);
        defer closure.deinit(allocator);
        try std.testing.expectEqual(@as(usize, 1), closure.effects.items.len);
        const effect = &closure.effects.items[0];
        var output: [1]bool = undefined;
        try std.testing.expectEqualDeep(EffectSummary.Outcome{ .failure = @enumFromInt(0) }, effect.execute(&.{0}, &[_]bool{false}, &output, 0));
        const expected: EffectSummary.Outcome = if (len == 1) .disabled else .normal;
        try std.testing.expectEqualDeep(expected, effect.execute(&.{0}, &[_]bool{true}, &output, 0));
    }
}

test "compositional flow keeps argument and continuation checks before a divergent cycle" {
    const allocator = std.testing.allocator;
    const ports = [_]Property{
        .{ .region = 0, .kind = .occupancy },
        .{ .region = 1, .kind = .authority },
    };
    var idle = try EffectSummary.publishIdentity(allocator, &ports);
    defer idle.deinit(allocator);
    var stop = try EffectSummary.disabledEffect(allocator, &ports);
    defer stop.deinit(allocator);
    const before: DiagnosticId = @enumFromInt(17);
    const after: DiagnosticId = @enumFromInt(23);
    const call: EffectSummary.CallTransition = .{
        .coordinates = &.{ 0, 1 },
        .origins = &.{},
        .input_count = 2,
        .arguments = &.{.{
            .operation = .{ .property = .{ .target = ports[0], .action = .{ .require = true } } },
            .diagnostic = before,
        }},
        .continuation = &.{.{
            .operation = .{ .property = .{ .target = ports[1], .action = .{ .require = true } } },
            .diagnostic = after,
        }},
    };
    for ([_]*const EffectSummary{ &idle, &stop }) |callee| {
        const flow = [_][]const EffectSummary.FlowEdge{
            &.{.{ .target = 1, .effect = callee, .call_transition = call }},
            &.{.{ .target = 1, .effect = &idle }},
            &.{},
        };
        var closed = try EffectSummary.closeFlow(allocator, &ports, &flow, 0, 2);
        defer closed.deinit(allocator);
        try std.testing.expectEqual(1, closed.effects.items.len);
        const effect = &closed.effects.items[0];
        try std.testing.expect(!effect.has_normal_exit);
        for ([_]bool{ false, true }) |initialized| {
            for ([_]bool{ false, true }) |authorized| {
                var output: [2]bool = undefined;
                const expected: EffectSummary.Outcome = if (!initialized)
                    .{ .failure = before }
                else if (callee.has_normal_exit and !authorized)
                    .{ .failure = after }
                else
                    .disabled;
                try std.testing.expectEqualDeep(expected, effect.execute(&.{ 0, 1 }, &[_]bool{ initialized, authorized }, &output, 0));
            }
        }
    }
}

test "sparse compositional graph factors returning iterations alongside identity" {
    const allocator = std.testing.allocator;
    const flag: Property = .{ .region = 0, .kind = .control };
    const stored: Property = .{ .region = 1, .kind = .local_control };
    const ports = [_]Property{ flag, stored };
    var arms: [2]EffectSummary = undefined;
    var initialized: usize = 0;
    defer for (arms[0..initialized]) |*arm| arm.deinit(allocator);
    for ([_]bool{ false, true }, &arms) |value, *arm| {
        var block: InstructionList = .{};
        defer block.deinit(allocator);
        try block.emit(allocator, flag, .{ .require = value });
        try block.emit(allocator, stored, .{ .set = value });
        arm.* = try EffectSummary.publishBlock(allocator, &block, &ports, 0);
        initialized += 1;
    }
    var closure = try EffectSummary.closeIterations(allocator, &ports, &.{ &arms[0], &arms[1] });
    defer closure.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), closure.effects.items.len);
    // Identity and each enabled update must survive.
    for ([_]bool{ false, true }) |value| {
        var saw_identity = false;
        var saw_update = false;
        for (closure.effects.items) |*effect| {
            var output: [2]bool = undefined;
            switch (effect.execute(&.{ 0, 1 }, &[_]bool{ value, !value }, &output, 0)) {
                .disabled => {},
                .failure => return error.UnexpectedDiagnostic,
                .normal => {
                    try std.testing.expectEqual(value, output[0]);
                    saw_identity = saw_identity or output[1] != value;
                    saw_update = saw_update or output[1] == value;
                },
            }
        }
        try std.testing.expect(saw_identity and saw_update);
    }
}

test "sparse compositional graph closes guarded iterations without retaining disabled paths" {
    const allocator = std.testing.allocator;
    const port: Property = .{ .region = 1, .kind = .occupancy };
    var block: InstructionList = .{};
    defer block.deinit(allocator);
    try block.emit(allocator, port, .{ .require = true });
    try block.emit(allocator, port, .{ .set = false });
    var arm = try EffectSummary.publishBlock(allocator, &block, &.{port}, 0);
    defer arm.deinit(allocator);
    var twice = try arm.then(allocator, &arm);
    defer twice.deinit(allocator);
    try std.testing.expect(twice.alwaysDisabled());

    var closure = try EffectSummary.closeIterations(allocator, &.{port}, &.{&arm});
    defer closure.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), closure.effects.items.len);
    try std.testing.expect(try EffectSummary.coversIterations(allocator, &.{&arm}, &.{
        &closure.effects.items[0], &closure.effects.items[1],
    }));
}

test "sparse compositional graph propagates separation through proven aliases" {
    const allocator = std.testing.allocator;
    var builder: EffectSummary.Builder = .{};
    defer builder.effect.deinit(allocator);
    defer builder.interned.deinit(allocator);
    defer builder.uses.deinit(allocator);
    defer builder.passed.deinit(allocator);
    defer builder.known_alias.deinit(allocator);
    try builder.effect.nodes.appendSlice(allocator, &.{ .{ .constant = false }, .{ .constant = true } });
    const disjoint = try builder.intern(allocator, .{ .select = .{ .read = 1, .write = 2, .value = .no, .fallback = .yes } });
    const same = try builder.intern(allocator, .{ .select = .{ .read = 0, .write = 1, .value = .yes, .fallback = .no } });
    const implied = try builder.intern(allocator, .{ .select = .{ .read = 0, .write = 2, .value = .no, .fallback = .yes } });
    try std.testing.expect(try builder.recordCheck(allocator, .{ .operand = disjoint, .expected = true, .origin = @enumFromInt(0) }));
    try std.testing.expect(try builder.recordCheck(allocator, .{ .operand = same, .expected = true, .origin = @enumFromInt(1) }));
    try std.testing.expect(try builder.recordCheck(allocator, .{ .operand = implied, .expected = true, .origin = @enumFromInt(2) }));
    try std.testing.expectEqual(@as(usize, 2), builder.effect.checks.items.len);
    try std.testing.expect(!try builder.recordCheck(allocator, .{ .operand = implied, .expected = false, .origin = @enumFromInt(3) }));
    try std.testing.expectEqual(@as(?DiagnosticId, @enumFromInt(3)), builder.effect.checks.items[2].origin);
    try std.testing.expectEqual(EffectSummary.Id.yes, builder.effect.checks.items[2].operand);
}

test "sparse compositional graph propagates generation equality across a call boundary" {
    const allocator = std.testing.allocator;
    const a: Property = .{ .region = 1, .kind = .generation };
    const b: Property = .{ .region = 2, .kind = .generation };
    const c: Property = .{ .region = 3, .kind = .generation };
    const ports = [_]Property{ a, b, c };
    var prefix: InstructionList = .{};
    defer prefix.deinit(allocator);
    try prefix.emitOperands(allocator, a, a, b, .{ .require_identity = true });
    try prefix.emitOperands(allocator, b, b, c, .{ .require_identity = true });
    var first = try EffectSummary.publish(allocator, &prefix, &ports);
    defer first.deinit(allocator);

    var suffix: InstructionList = .{};
    defer suffix.deinit(allocator);
    try suffix.emitOperands(allocator, a, a, c, .{ .require_identity = true });
    suffix.operations.items[0].diagnostic = @enumFromInt(17);
    var second = try EffectSummary.publish(allocator, &suffix, &ports);
    defer second.deinit(allocator);
    var combined = try first.then(allocator, &second);
    defer combined.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), combined.checks.items.len);
    try std.testing.expect(try first.sameEffect(allocator, &combined));
    try std.testing.expect(combined.checks_only);
    for (combined.outputs.items) |output|
        try std.testing.expectEqual(combined.outputs.items[0], output);

    // Rebind after normalization, with a caller slot that aliases a
    // checked slot but was absent from the callee's interface.
    const extra: Property = .{ .region = 4, .kind = .generation };
    var rebound = try combined.rebind(allocator, &.{ a, b, c, extra }, &.{ 0, 1, 2 });
    defer rebound.deinit(allocator);
    try std.testing.expect(rebound.checks_only);
    const extra_output = rebound.nodes.items[@intFromEnum(rebound.outputs.items[3])];
    try std.testing.expectEqualDeep(EffectSummary.Node{ .input = 3 }, extra_output);
    const first_generation: EffectSummary.Value = .{ .generation = .{ .invocation = 0, .name = 1 } };
    const other_generation: EffectSummary.Value = .{ .generation = .{ .invocation = 0, .name = 2 } };
    var values = [_]EffectSummary.Value{ first_generation, first_generation, other_generation, other_generation };
    const mapping = [_]u32{ 0, 1, 2, 2 };
    try std.testing.expectEqualDeep(EffectSummary.Outcome{ .failure = @enumFromInt(1) }, try rebound.executeChecked(allocator, &mapping, &values, &values, 1));
    values[2..].* = .{ first_generation, first_generation };
    try std.testing.expectEqualDeep(EffectSummary.Outcome.normal, try rebound.executeChecked(allocator, &mapping, &values, &values, 1));
    try std.testing.expectEqualDeep([_]EffectSummary.Value{first_generation} ** 4, values);
}

test "sparse compositional graph shares separation across properties of a region" {
    const allocator = std.testing.allocator;
    const occupancy_a: Property = .{ .region = 1, .kind = .occupancy };
    const occupancy_b: Property = .{ .region = 2, .kind = .occupancy };
    const authority_a: Property = .{ .region = 1, .kind = .authority };
    const authority_b: Property = .{ .region = 2, .kind = .authority };
    const ports = [_]Property{ occupancy_a, occupancy_b, authority_a, authority_b };

    const Stream = struct {
        remaining: []const elementary.Instruction,
        fn next(self: *@This(), _: std.mem.Allocator) error{}!?elementary.Instruction {
            if (self.remaining.len == 0) return null;
            const instruction = self.remaining[0];
            self.remaining = self.remaining[1..];
            return instruction;
        }
    };
    const instructions = [_]elementary.Instruction{
        .{ .operation = .{ .require_separation = .{ .relation = .identity, .operands = .{ occupancy_a, occupancy_b } } }, .diagnostic = @enumFromInt(0) },
        .{ .operation = .{ .property = .{ .target = authority_b, .action = .{ .require = true } } }, .diagnostic = @enumFromInt(1) },
        .{ .operation = .{ .property = .{ .target = authority_a, .action = .{ .set = false } } } },
        .{ .operation = .{ .property = .{ .target = authority_b, .action = .{ .require = true } } }, .diagnostic = @enumFromInt(2) },
    };
    var stream: Stream = .{ .remaining = &instructions };
    var summary = try EffectSummary.publishInstructions(allocator, &ports, &stream);
    defer summary.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), summary.checks.items.len);
    var before: Stream = .{ .remaining = instructions[0..2] };
    var prefix = try EffectSummary.publishInstructions(allocator, &ports, &before);
    defer prefix.deinit(allocator);
    var after: Stream = .{ .remaining = instructions[2..] };
    var suffix = try EffectSummary.publishInstructions(allocator, &ports, &after);
    defer suffix.deinit(allocator);
    var composed = try prefix.then(allocator, &suffix);
    defer composed.deinit(allocator);
    try std.testing.expect(try summary.sameEffect(allocator, &composed));

    var write: elementary.Instruction.Cursor = .{ .remaining = instructions[2..3] };
    var writer = try EffectSummary.publishInstructions(allocator, &ports, &write);
    defer writer.deinit(allocator);
    var check: elementary.Instruction.Cursor = .{ .remaining = instructions[0..1] };
    var separation = try EffectSummary.publishInstructions(allocator, &ports, &check);
    defer separation.deinit(allocator);
    var written_then_checked = try writer.then(allocator, &separation);
    defer written_then_checked.deinit(allocator);

    var output: [4]bool = undefined;
    try std.testing.expectEqual(@as(?DiagnosticId, @enumFromInt(0)), written_then_checked.apply(&.{ 0, 0, 0, 0 }, &.{ false, false, true, true }, &output));
    try std.testing.expectEqual(null, written_then_checked.apply(&.{ 0, 1, 0, 1 }, &.{ false, false, true, true }, &output));
    try std.testing.expectEqual([4]bool{ false, false, false, true }, output);
    try std.testing.expectEqual(@as(?DiagnosticId, @enumFromInt(0)), summary.apply(&.{ 0, 0, 0, 0 }, &.{ false, false, true, true }, &output));
    try std.testing.expectEqual(@as(?DiagnosticId, @enumFromInt(1)), summary.apply(&.{ 0, 1, 0, 1 }, &.{ false, false, true, false }, &output));
    try std.testing.expectEqual(null, summary.apply(&.{ 0, 1, 0, 1 }, &.{ false, false, true, true }, &output));
    try std.testing.expectEqual([4]bool{ false, false, false, true }, output);
}

test "sparse compositional graph compares alias predicates by region instead of property" {
    const allocator = std.testing.allocator;
    const occupancy_a: Property = .{ .region = 1, .kind = .occupancy };
    const occupancy_b: Property = .{ .region = 2, .kind = .occupancy };
    const authority_a: Property = .{ .region = 1, .kind = .authority };
    const authority_b: Property = .{ .region = 2, .kind = .authority };
    const ports = [_]Property{ occupancy_a, occupancy_b, authority_a, authority_b };

    const Stream = struct {
        instruction: ?elementary.Instruction,
        fn next(self: *@This(), _: std.mem.Allocator) error{}!?elementary.Instruction {
            const instruction = self.instruction;
            self.instruction = null;
            return instruction;
        }
    };
    var occupancy: Stream = .{ .instruction = .{
        .operation = .{ .require_separation = .{ .relation = .identity, .operands = .{ occupancy_a, occupancy_b } } },
        .diagnostic = @enumFromInt(0),
    } };
    var authority: Stream = .{ .instruction = .{
        .operation = .{ .require_separation = .{ .relation = .identity, .operands = .{ authority_b, authority_a } } },
        .diagnostic = @enumFromInt(0),
    } };
    var left = try EffectSummary.publishInstructions(allocator, &ports, &occupancy);
    defer left.deinit(allocator);
    var right = try EffectSummary.publishInstructions(allocator, &ports, &authority);
    defer right.deinit(allocator);
    try std.testing.expectEqual(try left.rootHash(), try right.rootHash());
    try std.testing.expect(try left.sameEffect(allocator, &right));
}

test "sparse compositional graph rebinds a callee and preserves extra caller aliases" {
    const allocator = std.testing.allocator;
    const source: Property = .{ .region = 1, .kind = .occupancy };
    const destination: Property = .{ .region = 2, .kind = .occupancy };
    const extra: Property = .{ .region = 3, .kind = .occupancy };
    var body: InstructionList = .{};
    defer body.deinit(allocator);
    try body.emitFrom(allocator, destination, source, .copy);
    try body.emit(allocator, source, .{ .set = false });
    var callee = try EffectSummary.publish(allocator, &body, &.{ source, destination });
    defer callee.deinit(allocator);

    const caller = [_]Property{ extra, destination, source };
    var bound = try callee.rebind(allocator, &caller, &.{ 2, 1 });
    defer bound.deinit(allocator);
    var baseline = try EffectSummary.publish(allocator, &body, &caller);
    defer baseline.deinit(allocator);
    var setup: InstructionList = .{};
    defer setup.deinit(allocator);
    try setup.emit(allocator, extra, .{ .set = true });
    var prefix = try EffectSummary.publish(allocator, &setup, &caller);
    defer prefix.deinit(allocator);
    var two_stage = try prefix.then(allocator, &bound);
    defer two_stage.deinit(allocator);
    var fused = try prefix.thenBound(allocator, &callee, &.{ 2, 1 });
    defer fused.deinit(allocator);

    var collapsed = try callee.rebind(allocator, &caller, &.{ 1, 1 });
    defer collapsed.deinit(allocator);
    const partitions = [_][3]u32{
        .{ 0, 0, 0 }, .{ 0, 0, 1 }, .{ 0, 1, 0 }, .{ 0, 1, 1 }, .{ 0, 1, 2 },
    };
    for (partitions) |mapping| {
        for (0..8) |bits| {
            var cells = [3]bool{ bits & 1 != 0, bits & 2 != 0, bits & 4 != 0 };
            const input = [3]bool{ cells[mapping[0]], cells[mapping[1]], cells[mapping[2]] };
            var expected: [3]bool = undefined;
            var actual: [3]bool = undefined;
            try std.testing.expectEqual(null, baseline.apply(&mapping, &input, &expected));
            try std.testing.expectEqual(null, bound.apply(&mapping, &input, &actual));
            try std.testing.expectEqual(expected, actual);

            try std.testing.expectEqual(null, two_stage.apply(&mapping, &input, &expected));
            try std.testing.expectEqual(null, fused.apply(&mapping, &input, &actual));
            try std.testing.expectEqual(expected, actual);

            cells[mapping[1]] = false;
            try std.testing.expectEqual(null, collapsed.apply(&mapping, &input, &actual));
            try std.testing.expectEqual([3]bool{ cells[mapping[0]], cells[mapping[1]], cells[mapping[2]] }, actual);
        }
    }
}

test "sparse compositional graph rebinding releases exits after a definite diagnostic" {
    const allocator = std.testing.allocator;
    const a: Property = .{ .region = 1, .kind = .occupancy };
    const b: Property = .{ .region = 2, .kind = .occupancy };
    var requested: [2]usize = undefined;
    for ([_]usize{ 1, 4096 }, &requested) |depth, *bytes| {
        var effect: EffectSummary = .{ .ports = try allocator.dupe(Property, &.{ a, b }) };
        defer effect.deinit(allocator);
        try effect.nodes.appendSlice(allocator, &.{
            .{ .constant = false },
            .{ .constant = true },
            .{ .select = .{ .read = 0, .write = 1, .value = .no, .fallback = .yes } },
        });
        try effect.checks.append(allocator, .{ .operand = @enumFromInt(2), .expected = true, .origin = @enumFromInt(17) });
        var output: EffectSummary.Id = .no;
        for (0..depth) |_| {
            const next: EffectSummary.Id = @enumFromInt(effect.nodes.items.len);
            try effect.nodes.append(allocator, .{ .select = .{
                .read = 0,
                .write = 1,
                .value = .yes,
                .fallback = output,
            } });
            output = next;
        }
        try effect.outputs.appendSlice(allocator, &.{ output, output });

        var tracking = std.testing.FailingAllocator.init(allocator, .{});
        const gpa = tracking.allocator();
        var bound = try effect.rebind(gpa, &.{a}, &.{ 0, 0 });
        defer bound.deinit(gpa);
        bytes.* = tracking.allocated_bytes - tracking.freed_bytes;
        try std.testing.expectEqual(@as(usize, 2), bound.nodes.items.len);
        var values: [1]bool = undefined;
        try std.testing.expectEqual(@as(?DiagnosticId, @enumFromInt(17)), bound.apply(&.{0}, &.{false}, &values));
    }
    try std.testing.expectEqual(requested[0], requested[1]);
}

test "sparse compositional graph binds provenance only for surviving callee checks" {
    const allocator = std.testing.allocator;
    const port: Property = .{ .region = 1, .kind = .occupancy };
    var write: InstructionList = .{};
    defer write.deinit(allocator);
    try write.emit(allocator, port, .{ .set = true });
    var first = try EffectSummary.publish(allocator, &write, &.{port});
    defer first.deinit(allocator);
    var check: InstructionList = .{};
    defer check.deinit(allocator);
    try check.emit(allocator, port, .{ .require = true });
    var callee = try EffectSummary.publish(allocator, &check, &.{port});
    defer callee.deinit(allocator);
    const Binding = struct {
        fn resolve(_: *anyopaque, _: std.mem.Allocator, _: DiagnosticId) anyerror!DiagnosticId {
            return error.UnexpectedDiagnosticBinding;
        }
    };
    var result = try callee.composeBound(allocator, &.{port}, &.{0}, &first, .{
        .context = &write,
        .resolve = Binding.resolve,
    });
    defer result.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), result.checks.items.len);
    try std.testing.expectEqualSlices(EffectSummary.Id, &.{.yes}, result.outputs.items);
}

test "compositional frame keeps a terminal invalidation through binding and discharges private storage" {
    const allocator = std.testing.allocator;
    const generation: Property = .{ .region = 0, .kind = .generation };
    const local: Property = .{ .region = Property.lexicalRegion(0), .kind = .generation };
    const change: elementary.Instruction = .{ .operation = .{ .property = .{ .target = generation, .action = .fresh } } };
    var cursor: elementary.Instruction.Cursor = .{ .remaining = &.{ change, change } };
    var renewal = try EffectSummary.publishInstructions(allocator, &.{generation}, &cursor);
    defer renewal.deinit(allocator);
    var stop = try EffectSummary.disabledEffect(allocator, &.{generation});
    defer stop.deinit(allocator);
    var terminal = try renewal.then(allocator, &stop);
    defer terminal.deinit(allocator);
    try std.testing.expect(!terminal.has_normal_exit);
    try std.testing.expect(!try terminal.sameEffect(allocator, &stop));
    var wrapper = try terminal.rebind(allocator, &.{ local, generation }, &.{1});
    defer wrapper.deinit(allocator);
    try std.testing.expectEqual(1, wrapper.checks.items.len);
    const root = wrapper.checks.items[0];
    try std.testing.expectEqual(.invalidate, root.use);
    try std.testing.expectEqual(1, wrapper.nodes.items[@intFromEnum(root.operand)].storage_identity);
    var private = try terminal.rebind(allocator, &.{local}, &.{0});
    defer private.deinit(allocator);
    try std.testing.expect(private.alwaysDisabled());
}

test "sparse compositional graph projects discarded generations after repeated composition" {
    const allocator = std.testing.allocator;
    const generation: Property = .{ .region = 1, .kind = .generation };
    var block: InstructionList = .{};
    defer block.deinit(allocator);
    try block.emit(allocator, generation, .fresh);
    var renewal = try EffectSummary.publish(allocator, &block, &.{generation});
    defer renewal.deinit(allocator);
    var current = renewal.share();
    defer current.deinit(allocator);
    for (0..1000) |_| {
        const next = try current.then(allocator, &renewal);
        current.deinit(allocator);
        current = next;
        // Two constants, the entry storage name and a single fresh exit.
        try std.testing.expectEqual(@as(usize, 4), current.nodes.items.len);
        try std.testing.expectEqual(1, current.checks.items.len);
        try std.testing.expectEqual(.invalidate, current.checks.items[0].use);
    }
    try std.testing.expect(try renewal.sameEffect(allocator, &current));
}

test "sparse compositional graph validates evaluated region bindings and snapshots outputs" {
    const allocator = std.testing.allocator;
    const occupied: Property = .{ .region = 1, .kind = .occupancy };
    const authority: Property = .{ .region = 1, .kind = .authority };
    const generation: Property = .{ .region = 2, .kind = .generation };
    var block: InstructionList = .{};
    defer block.deinit(allocator);
    try block.emitFrom(allocator, authority, occupied, .copy);
    try block.emit(allocator, occupied, .{ .set = false });
    var effect = try EffectSummary.publish(allocator, &block, &.{ occupied, authority, generation });
    defer effect.deinit(allocator);

    var values = [_]EffectSummary.Value{
        .{ .boolean = true },
        .{ .boolean = false },
        .{ .generation = .{ .invocation = 0, .name = 7 } },
    };
    try std.testing.expectError(error.InvalidInterface, effect.executeChecked(allocator, &.{ 0, 1, 2 }, &values, &values, 1));
    try std.testing.expectError(error.InvalidInterface, effect.executeChecked(allocator, &.{ 0, 0, 2 }, &values, &values, 0));
    try std.testing.expectEqualDeep(EffectSummary.Outcome.normal, try effect.executeChecked(allocator, &.{ 0, 0, 2 }, &values, &values, 1));
    try std.testing.expect(!values[0].boolean);
    try std.testing.expect(values[1].boolean);
}

test "compositional overlap separates caller inputs from by-value fields only across frames" {
    const facts: EffectSummary.AliasFacts = .{};
    const local = Property.fieldRegion(1, false);
    const sibling = Property.fieldRegion(2, false);
    const borrowed = Property.fieldRegion(3, true);
    for ([_]u32{ 0, borrowed }) |external| {
        try std.testing.expectEqual(false, facts.relation(local, external, .overlap));
        try std.testing.expectEqual(false, facts.relation(external, local, .overlap));
    }
    try std.testing.expectEqual(true, facts.relation(local, local, .overlap));
    try std.testing.expectEqual(false, facts.relation(local, sibling, .identity));
    try std.testing.expectEqual(null, facts.relation(local, sibling, .overlap));
    try std.testing.expectEqual(null, facts.relation(0, borrowed, .overlap));
}

test "sparse compositional graph separates storage overlap from coordinate equality" {
    const allocator = std.testing.allocator;
    const a: Property = .{ .region = 0, .kind = .occupancy };
    const b: Property = .{ .region = 1, .kind = .occupancy };
    const ports = [_]Property{ a, b };
    const Stream = struct {
        instruction: ?elementary.Instruction,

        pub fn next(self: *@This(), _: std.mem.Allocator) !?elementary.Instruction {
            const instruction = self.instruction;
            self.instruction = null;
            return instruction;
        }
    };
    var distinct: Stream = .{ .instruction = .{ .operation = .{ .require_separation = .{ .relation = .identity, .operands = .{ a, b } } }, .diagnostic = @enumFromInt(0) } };
    var disjoint: Stream = .{ .instruction = .{ .operation = .{ .require_separation = .{ .relation = .overlap, .operands = .{ a, b } } }, .diagnostic = @enumFromInt(1) } };
    var first = try EffectSummary.publishInstructions(allocator, &ports, &distinct);
    defer first.deinit(allocator);
    var second = try EffectSummary.publishInstructions(allocator, &ports, &disjoint);
    defer second.deinit(allocator);
    var effect = try first.thenBound(allocator, &second, &.{ 1, 0 });
    defer effect.deinit(allocator);
    var separated_first = try second.thenBound(allocator, &first, &.{ 1, 0 });
    defer separated_first.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), separated_first.checks.items.len);
    try std.testing.expectEqual(@as(?DiagnosticId, @enumFromInt(1)), separated_first.checks.items[0].origin);

    const Relation = struct {
        fn mayOverlap(context: *const anyopaque, left: u32, right: u32) bool {
            const overlapping: *const bool = @ptrCast(@alignCast(context));
            return overlapping.* and @min(left, right) == 10 and @max(left, right) == 11;
        }
    };
    const values = [_]EffectSummary.Value{ .{ .boolean = true }, .{ .boolean = true } };
    const cases = [_]struct { mapping: [2]u32, overlaps: bool, expected: EffectSummary.Outcome }{
        .{ .mapping = .{ 10, 10 }, .overlaps = true, .expected = .{ .failure = @enumFromInt(0) } },
        .{ .mapping = .{ 10, 11 }, .overlaps = true, .expected = .{ .failure = @enumFromInt(1) } },
        .{ .mapping = .{ 10, 11 }, .overlaps = false, .expected = .normal },
    };
    for (&cases) |*case| {
        var output = [_]EffectSummary.Value{ .{ .boolean = false }, .{ .boolean = false } };
        const before = output;
        const outcome = try effect.executeCheckedWithOverlap(allocator, &case.mapping, &values, &output, 1, .{
            .context = &case.overlaps,
            .mayOverlap = Relation.mayOverlap,
        });
        try std.testing.expectEqualDeep(case.expected, outcome);
        try std.testing.expectEqualDeep(if (outcome == .normal) values else before, output);
        output = before;
        const reversed = try separated_first.executeCheckedWithOverlap(allocator, &case.mapping, &values, &output, 1, .{
            .context = &case.overlaps,
            .mayOverlap = Relation.mayOverlap,
        });
        const expected: EffectSummary.Outcome = if (case.expected == .normal) .normal else .{ .failure = @enumFromInt(1) };
        try std.testing.expectEqualDeep(expected, reversed);
        try std.testing.expectEqualDeep(if (reversed == .normal) values else before, output);
    }
}

test "sparse compositional graph reads only entry properties used by obligations" {
    const allocator = std.testing.allocator;
    const occupancy: Property = .{ .region = 0, .kind = .occupancy };
    const generation: Property = .{ .region = 0, .kind = .generation };
    var block: InstructionList = .{};
    defer block.deinit(allocator);
    try block.emit(allocator, occupancy, .{ .require = true });
    try block.emit(allocator, generation, .fresh);
    var summary = try EffectSummary.publish(allocator, &block, &.{ occupancy, generation });
    defer summary.deinit(allocator);

    const Entry = struct {
        initialized: bool,
        count: *usize,

        pub fn load(self: @This(), property: Property) EffectSummary.Value {
            std.debug.assert(std.meta.eql(property, occupancy));
            self.count.* += 1;
            return .{ .boolean = self.initialized };
        }
    };
    for ([_]bool{ true, false }) |initialized| {
        var count: usize = 0;
        const outcome = summary.checkEntry(&.{ 0, 0 }, Entry{ .initialized = initialized, .count = &count }, 1, null);
        const expected: EffectSummary.Outcome = if (initialized) .normal else .{ .failure = @enumFromInt(0) };
        try std.testing.expectEqualDeep(expected, outcome);
        try std.testing.expectEqual(@as(usize, 1), count);
    }
}

test "sparse compositional graph shares terminal effects across non-positional calls" {
    const allocator = std.testing.allocator;
    const a: Property = .{ .region = 0, .kind = .occupancy };
    const b: Property = .{ .region = 1, .kind = .occupancy };
    var block: InstructionList = .{};
    defer block.deinit(allocator);
    try block.emit(allocator, a, .{ .require = true });
    try block.emit(allocator, a, .{ .set = false });
    try block.emit(allocator, a, .{ .require = true });
    var prefix = try EffectSummary.publish(allocator, &block, &.{ a, b });
    defer prefix.deinit(allocator);
    var callee = try EffectSummary.publish(allocator, &.{}, &.{a});
    defer callee.deinit(allocator);

    try std.testing.expectError(error.InvalidInterface, prefix.thenBound(allocator, &callee, &.{2}));
    var result = try prefix.thenBound(allocator, &callee, &.{1});
    defer result.deinit(allocator);
    try std.testing.expectEqual(prefix.nodes.items.ptr, result.nodes.items.ptr);
    try std.testing.expectEqual(prefix.checks.items.ptr, result.checks.items.ptr);
    for ([_]bool{ false, true }, [_]u32{ 0, 2 }) |initialized, diagnostic| {
        var output = [_]bool{ true, false };
        try std.testing.expectEqual(@as(?DiagnosticId, @enumFromInt(diagnostic)), result.apply(&.{ 0, 1 }, &.{ initialized, false }, &output));
        try std.testing.expectEqual([2]bool{ true, false }, output);
    }
}

test "sparse compositional graph distinguishes empty normal and disabled interfaces" {
    const allocator = std.testing.allocator;
    var identity = try EffectSummary.publish(allocator, &.{}, &.{});
    defer identity.deinit(allocator);
    var disabled = try EffectSummary.disabledEffect(allocator, &.{});
    defer disabled.deinit(allocator);
    try std.testing.expect(identity.has_normal_exit);
    try std.testing.expect(!disabled.has_normal_exit);
    try std.testing.expectEqualDeep(EffectSummary.Outcome.normal, identity.execute(&.{}, @as([]const bool, &.{}), @as([]bool, &.{}), 0));

    const port: Property = .{ .region = 0, .kind = .occupancy };
    var lifted = try disabled.rebind(allocator, &.{port}, &.{});
    defer lifted.deinit(allocator);
    try std.testing.expect(!lifted.has_normal_exit);
    var output = [_]bool{true};
    try std.testing.expectEqualDeep(EffectSummary.Outcome.disabled, lifted.execute(&.{0}, &[_]bool{false}, &output, 0));
    try std.testing.expect(output[0]);
}

test "sparse compositional graph reduces separated writes before building read terms" {
    const allocator = std.testing.allocator;
    const a: Property = .{ .region = 0, .kind = .occupancy };
    const b: Property = .{ .region = 1, .kind = .occupancy };
    var builder: EffectSummary.Builder = .{ .effect = .{ .ports = try allocator.dupe(Property, &.{ a, b }) } };
    defer builder.effect.deinit(allocator);
    defer builder.interned.deinit(allocator);
    defer builder.uses.deinit(allocator);
    defer builder.known_alias.deinit(allocator);
    defer builder.writes.deinit(allocator);
    try builder.effect.nodes.appendSlice(allocator, &.{ .{ .constant = false }, .{ .constant = true } });
    try builder.write(allocator, 0, .occupancy, .yes);

    try builder.known_alias.establish(allocator, a.region, b.region, .identity, false);
    const separated = try builder.read(allocator, 1, builder.effect.ports);
    try std.testing.expectEqualDeep(EffectSummary.Node{ .input = 1 }, builder.effect.nodes.items[@intFromEnum(separated)]);
    try std.testing.expectEqual(@as(usize, 3), builder.effect.nodes.items.len);
}

test "sparse compositional graph skips a large branch after a prefix separation check" {
    const allocator = std.testing.allocator;
    const a: Property = .{ .region = 0, .kind = .occupancy };
    const b: Property = .{ .region = 1, .kind = .occupancy };
    const ports = [_]Property{ a, b };

    const Stream = struct {
        emitted: bool = false,
        fn next(self: *@This(), _: std.mem.Allocator) error{}!?elementary.Instruction {
            if (self.emitted) return null;
            self.emitted = true;
            return .{
                .operation = .{ .require_separation = .{ .operands = .{ a, b }, .relation = .identity } },
                .diagnostic = @enumFromInt(0),
            };
        }
    };
    var stream: Stream = .{};
    var prefix = try EffectSummary.publishInstructions(allocator, &ports, &stream);
    defer prefix.deinit(allocator);
    var baseline: ?usize = null;

    for ([_]usize{ 1, 4096 }) |depth| {
        var callee: EffectSummary = .{ .ports = try allocator.dupe(Property, &ports) };
        defer callee.deinit(allocator);
        try callee.nodes.appendSlice(allocator, &.{ .{ .constant = false }, .{ .constant = true }, .{ .input = 1 } });
        var branch: EffectSummary.Id = @enumFromInt(2);
        // Use the layout relation so these terms remain conditional even
        // after establishing that the coordinates have different identities.
        for (0..depth) |index| {
            try callee.nodes.append(allocator, .{ .select = .{
                .read = 0,
                .write = 1,
                .relation = .overlap,
                .value = if (index % 2 == 0) .no else .yes,
                .fallback = branch,
            } });
            branch = @enumFromInt(callee.nodes.items.len - 1);
        }
        try callee.nodes.append(allocator, .{ .select = .{ .read = 0, .write = 1, .value = branch, .fallback = @enumFromInt(2) } });
        try callee.nodes.append(allocator, .{ .input = 0 });
        try callee.outputs.appendSlice(allocator, &.{ @enumFromInt(callee.nodes.items.len - 1), @enumFromInt(callee.nodes.items.len - 2) });
        var tracker = std.testing.FailingAllocator.init(allocator, .{});
        const tracked = tracker.allocator();
        {
            var composed = try prefix.then(tracked, &callee);
            defer composed.deinit(tracked);
            const retained = tracker.allocated_bytes - tracker.freed_bytes;
            if (baseline) |expected| {
                try std.testing.expectEqual(expected, retained);
            } else baseline = retained;

            var output: [2]bool = undefined;
            try std.testing.expectEqual(null, composed.apply(&.{ 0, 1 }, &.{ false, true }, &output));
            try std.testing.expectEqual([2]bool{ false, true }, output);
            try std.testing.expectEqual(@as(?DiagnosticId, @enumFromInt(0)), composed.apply(&.{ 0, 0 }, &.{ true, true }, &output));
        }
        try std.testing.expectEqual(tracker.allocated_bytes, tracker.freed_bytes);
    }
}

test "sparse compositional graph keeps diagnostic fingerprints local to published roots" {
    const allocator = std.testing.allocator;
    const port: Property = .{ .region = 0, .kind = .occupancy };
    var block: InstructionList = .{};
    defer block.deinit(allocator);
    try block.emit(allocator, port, .{ .require = true });
    var original = try EffectSummary.publish(allocator, &block, &.{port});
    defer original.deinit(allocator);
    const original_hash = try original.rootHash();

    const Remap = struct {
        fn resolve(_: *anyopaque, _: std.mem.Allocator, origin: DiagnosticId) anyerror!DiagnosticId {
            return @enumFromInt(@intFromEnum(origin) + 1);
        }
    };
    var context: u8 = 0;
    var rebound = try original.bindDiagnostics(allocator, .{ .context = &context, .resolve = Remap.resolve });
    defer rebound.deinit(allocator);
    try std.testing.expectEqual(original.nodes.items.ptr, rebound.nodes.items.ptr);
    try std.testing.expectEqual(original.outputs.items.ptr, rebound.outputs.items.ptr);
    try std.testing.expect(original_hash != try rebound.rootHash());
    try std.testing.expect(!try original.sameEffect(allocator, &rebound));

    rebound.setDiagnosticOrigin(0, @enumFromInt(0));
    try std.testing.expectEqual(original_hash, try rebound.rootHash());
    var closure: EffectSummary.Closure = .{};
    defer closure.deinit(allocator);
    var index: EffectSummary.EffectIndex = .empty;
    defer index.deinit(allocator);
    try closure.appendDistinct(allocator, &index, original.share());
    try closure.appendDistinct(allocator, &index, rebound.share());
    try std.testing.expectEqual(@as(usize, 1), closure.effects.items.len);
}

test "sparse compositional graph bounds write storage by distinct ports" {
    const allocator = std.testing.allocator;
    const ports = [_]Property{
        .{ .region = 0, .kind = .occupancy },
        .{ .region = 1, .kind = .occupancy },
        .{ .region = 2, .kind = .occupancy },
    };
    var tracker = std.testing.FailingAllocator.init(allocator, .{});
    const tracked = tracker.allocator();
    var builder = try EffectSummary.Builder.init(tracked, &ports, null);
    defer builder.deinit(tracked);

    for (0..ports.len) |port| try builder.write(tracked, @intCast(port), .occupancy, .no);
    const allocated = tracker.allocated_bytes;
    for (0..4096) |_| {
        try builder.write(tracked, 0, .occupancy, .yes);
        try builder.write(tracked, 2, .occupancy, .yes);
        try builder.write(tracked, 1, .occupancy, .no);
    }
    try std.testing.expectEqual(ports.len, builder.writes.count());
    try std.testing.expectEqual(allocated, tracker.allocated_bytes);

    const output = try builder.read(tracked, 0, &ports);
    try std.testing.expectEqualDeep(EffectSummary.Node{ .constant = false }, builder.effect.resolveLeaf(output, &.{ 0, 0, 1 }, null));
    try std.testing.expectEqualDeep(EffectSummary.Node{ .constant = true }, builder.effect.resolveLeaf(output, &.{ 0, 1, 0 }, null));
}

test "sparse compositional graph a proven alias hides earlier writes before term construction" {
    const allocator = std.testing.allocator;
    var ports: [130]Property = undefined;
    for (&ports, 0..) |*property, region| property.* = .{ .region = @intCast(region), .kind = .occupancy };
    var builder = try EffectSummary.Builder.init(allocator, &ports, null);
    defer builder.deinit(allocator);
    for (1..ports.len - 1) |port| try builder.write(allocator, @intCast(port), .occupancy, if (port % 2 == 0) .no else .yes);
    const last = ports.len - 1;
    try builder.write(allocator, last, .occupancy, .yes);
    try builder.known_alias.establish(allocator, 0, last, .identity, true);
    try std.testing.expectEqual(EffectSummary.Id.yes, try builder.read(allocator, 0, &ports));
    try std.testing.expectEqual(@as(usize, 2), builder.effect.nodes.items.len);
}

test "sparse compositional graph shares positional rebindings and framed identities" {
    const allocator = std.testing.allocator;
    const a: Property = .{ .region = 0, .kind = .occupancy };
    const b: Property = .{ .region = 1, .kind = .occupancy };
    var block: InstructionList = .{};
    defer block.deinit(allocator);
    try block.emit(allocator, a, .{ .set = true });
    var prefix = try EffectSummary.publish(allocator, &block, &.{ a, b });
    defer prefix.deinit(allocator);
    var identity = try EffectSummary.publish(allocator, &.{}, &.{a});
    defer identity.deinit(allocator);

    var no_allocations = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    var rebound = try prefix.rebind(no_allocations.allocator(), prefix.ports, &.{ 0, 1 });
    defer rebound.deinit(allocator);
    try std.testing.expectEqual(prefix.owner, rebound.owner);

    var composed = try prefix.thenBound(allocator, &identity, &.{1});
    defer composed.deinit(allocator);
    try std.testing.expectEqual(prefix.owner, composed.owner);
}

test "sparse compositional graph a stop preserves earlier obligations" {
    const allocator = std.testing.allocator;
    const port: Property = .{ .region = 0, .kind = .occupancy };
    const Stream = struct {
        remaining: []const elementary.Instruction,

        pub fn next(self: *@This(), _: std.mem.Allocator) error{}!?elementary.Instruction {
            if (self.remaining.len == 0) return null;
            defer self.remaining = self.remaining[1..];
            return self.remaining[0];
        }
    };
    var stream: Stream = .{ .remaining = &.{
        .{ .operation = .{ .property = .{ .target = port, .action = .{ .require = true } } }, .diagnostic = @enumFromInt(0) },
        .{ .operation = .stop },
        .{ .operation = .{ .property = .{ .target = port, .action = .{ .require = false } } }, .diagnostic = @enumFromInt(1) },
    } };
    var effect = try EffectSummary.publishInstructions(allocator, &.{port}, &stream);
    defer effect.deinit(allocator);
    try std.testing.expect(!effect.has_normal_exit);
    try std.testing.expectEqual(@as(usize, 1), stream.remaining.len);
    var output = [_]bool{true};
    try std.testing.expectEqualDeep(EffectSummary.Outcome.disabled, effect.execute(&.{0}, &[_]bool{true}, &output, 0));
    try std.testing.expectEqualDeep(EffectSummary.Outcome{ .failure = @enumFromInt(0) }, effect.execute(&.{0}, &[_]bool{false}, &output, 0));
    try std.testing.expect(output[0]);
}

test "sparse compositional graph composes guarded alternatives through a caller binding" {
    const allocator = std.testing.allocator;
    const formal: Property = .{ .region = 0, .kind = .occupancy };
    const caller_ports = [_]Property{ formal, .{ .region = 1, .kind = .occupancy } };
    var caller = try EffectSummary.publish(allocator, &.{}, &caller_ports);
    defer caller.deinit(allocator);
    const prefix: EffectSummary.Closure = .{ .effects = .fromOwnedSlice((&caller)[0..1]) };
    var arms: [2]EffectSummary = undefined;
    var initialized: usize = 0;
    defer for (arms[0..initialized]) |*arm| arm.deinit(allocator);
    for ([_]bool{ false, true }, &arms) |expected, *arm| {
        var block: InstructionList = .{};
        defer block.deinit(allocator);
        try block.emit(allocator, formal, .{ .require = expected });
        try block.emit(allocator, formal, .{ .set = !expected });
        arm.* = try EffectSummary.publishBlock(allocator, &block, &.{formal}, 0);
        initialized += 1;
    }
    var composed = try prefix.thenBound(allocator, &.{ &arms[0], &arms[1] }, &.{1});
    defer composed.deinit(allocator);
    for ([_]bool{ false, true }) |input| {
        var normal: usize = 0;
        for (composed.effects.items) |*effect| {
            var output: [2]bool = undefined;
            switch (effect.execute(&.{ 0, 1 }, &[_]bool{ false, input }, &output, 0)) {
                .normal => {
                    normal += 1;
                    try std.testing.expectEqual([2]bool{ false, !input }, output);
                },
                .disabled => {},
                .failure => return error.UnexpectedDiagnostic,
            }
        }
        try std.testing.expectEqual(@as(usize, 1), normal);
    }
}

test "sparse compositional graph closes renewal without updating a snapshot of the same region" {
    const allocator = std.testing.allocator;
    const generation: Property = .{ .region = 1, .kind = .generation };
    const snapshot: Property = .{ .region = 1, .kind = .generation_snapshot };
    const ports = [_]Property{ generation, snapshot };
    const mapping = [_]u32{ 0, 0 };

    var save: InstructionList = .{};
    defer save.deinit(allocator);
    try save.emitFrom(allocator, snapshot, generation, .copy);
    const copy: elementary.Instruction = .{ .operation = .{ .property = .{
        .action = .copy,
        .target = snapshot,
        .source = generation,
    } } };
    var stream: elementary.Instruction.Cursor = .{ .remaining = &.{copy} };
    var lowered = try EffectSummary.publishInstructions(allocator, &ports, &stream);
    defer lowered.deinit(allocator);
    var capture = try EffectSummary.publish(allocator, &save, &ports);
    defer capture.deinit(allocator);
    try std.testing.expect(try capture.sameEffect(allocator, &lowered));
    var block: InstructionList = .{};
    defer block.deinit(allocator);
    try block.emitOperands(allocator, generation, generation, snapshot, .{ .require_identity = true });
    try block.emit(allocator, generation, .fresh);
    var iteration = try EffectSummary.publish(allocator, &block, &ports);
    defer iteration.deinit(allocator);
    var loop = try EffectSummary.closeLoop(allocator, &ports, &.{&iteration}, &.{});
    defer loop.deinit(allocator);
    var entered = try capture.thenBound(allocator, &iteration, &.{ 0, 1 });
    defer entered.deinit(allocator);

    const generation_at_entry: EffectSummary.Value = .{ .generation = .{ .invocation = 0, .name = 1 } };
    const stale: EffectSummary.Value = .{ .generation = .{ .invocation = 0, .name = 2 } };
    const input = [_]EffectSummary.Value{ generation_at_entry, stale };
    var output: [2]EffectSummary.Value = undefined;
    try std.testing.expectEqualDeep(EffectSummary.Outcome.normal, try entered.executeChecked(allocator, &mapping, &input, &output, 1));
    try std.testing.expectEqualDeep(generation_at_entry, output[1]);
    try std.testing.expect(!std.meta.eql(output[0], output[1]));
    try std.testing.expectEqualDeep(EffectSummary.Outcome{ .failure = @enumFromInt(0) }, try iteration.executeChecked(allocator, &mapping, &output, &output, 2));

    // There is no normal exit, but a second iteration can still fail.
    const current = [_]EffectSummary.Value{ generation_at_entry, generation_at_entry };
    var fails = false;
    for (loop.effects.items) |*effect| {
        switch (try effect.executeChecked(allocator, &mapping, &current, &output, 1)) {
            .failure => |origin| {
                try std.testing.expectEqual(@as(DiagnosticId, @enumFromInt(0)), origin);
                fails = true;
            },
            .disabled => {},
            .normal => return error.UnexpectedLoopExit,
        }
    }
    try std.testing.expect(fails);
}

test "sparse compositional graph rebinds diagnostics without copying large exits" {
    const allocator = std.testing.allocator;
    const Remap = struct {
        fn resolve(_: *anyopaque, _: std.mem.Allocator, origin: DiagnosticId) anyerror!DiagnosticId {
            return @enumFromInt(@intFromEnum(origin) + 1);
        }
    };
    var context: u8 = 0;
    var allocated: [2]usize = undefined;
    for ([_]usize{ 1, 4096 }, &allocated) |count, *bytes| {
        var original_allocator = std.testing.FailingAllocator.init(allocator, .{});
        const owner = original_allocator.allocator();
        const ports = try allocator.alloc(Property, count);
        defer allocator.free(ports);
        for (ports, 0..) |*port, index|
            port.* = .{ .region = @intCast(index), .kind = .occupancy };
        var body: InstructionList = .{};
        defer body.deinit(allocator);
        try body.emit(allocator, ports[0], .{ .require = true });

        var tracker = std.testing.FailingAllocator.init(allocator, .{});
        const caller = tracker.allocator();
        var rebound = blk: {
            var original = try EffectSummary.publish(owner, &body, ports);
            defer original.deinit(owner);
            break :blk try original.bindDiagnostics(caller, .{ .context = &context, .resolve = Remap.resolve });
        };
        {
            defer rebound.deinit(caller);
            bytes.* = tracker.allocated_bytes;
            try std.testing.expectEqual(count, rebound.outputs.items.len);
            try std.testing.expectEqualDeep(EffectSummary.ExitLeaf{ .boolean = true }, rebound.exitLeaf(0, &.{}, null).?);
            try std.testing.expectEqual(@as(?DiagnosticId, @enumFromInt(1)), rebound.checks.items[0].origin);
        }
        try std.testing.expectEqual(tracker.allocated_bytes, tracker.freed_bytes);
        try std.testing.expectEqual(original_allocator.allocated_bytes, original_allocator.freed_bytes);
    }
    try std.testing.expectEqual(allocated[0], allocated[1]);
}

test "sparse compositional graph reuses a large published interface when binding a terminal prefix" {
    const allocator = std.testing.allocator;
    var allocated: [2]usize = undefined;
    for ([_]usize{ 2, 4096 }, &allocated) |count, *bytes| {
        const ports = try allocator.alloc(Property, count);
        defer allocator.free(ports);
        for (ports, 0..) |*port, index|
            port.* = .{ .region = @intCast(index), .kind = .occupancy };
        var stop: elementary.Instruction.Cursor = .{ .remaining = &.{.{ .operation = .stop }} };
        var prefix = try EffectSummary.publishInstructions(allocator, ports, &stop);
        defer prefix.deinit(allocator);

        var suffix = try EffectSummary.publish(allocator, &.{}, ports[0..1]);
        defer suffix.deinit(allocator);
        var tracker = std.testing.FailingAllocator.init(allocator, .{});
        {
            var bound = try prefix.thenBound(tracker.allocator(), &suffix, &.{1});
            defer bound.deinit(tracker.allocator());
            try std.testing.expectEqual(prefix.owner, bound.owner);
            bytes.* = tracker.allocated_bytes;
        }
        try std.testing.expectEqual(tracker.allocated_bytes, tracker.freed_bytes);
        try std.testing.expectError(error.InvalidInterface, prefix.thenBound(allocator, &suffix, &.{@intCast(count)}));
    }
    try std.testing.expectEqual(allocated[0], allocated[1]);
}

test "sparse compositional graph shares coordinates without retaining replaced terms" {
    const allocator = std.testing.allocator;
    const generation: Property = .{ .region = 1, .kind = .generation };
    const storage: Property = .{ .region = 1, .kind = .occupancy };
    const ports = [_]Property{ generation, storage };
    var renew: InstructionList = .{};
    defer renew.deinit(allocator);
    try renew.emit(allocator, generation, .fresh);
    var overwrite: InstructionList = .{};
    defer overwrite.deinit(allocator);
    try overwrite.emit(allocator, generation, .fresh);
    try overwrite.emit(allocator, storage, .{ .set = true });
    var suffix = try EffectSummary.publish(allocator, &overwrite, &ports);
    defer suffix.deinit(allocator);

    var tracker = std.testing.FailingAllocator.init(allocator, .{});
    const owner = tracker.allocator();
    var composed = blk: {
        var prefix = try EffectSummary.publish(owner, &renew, &ports);
        defer prefix.deinit(owner);
        var result = try prefix.then(allocator, &suffix);
        errdefer result.deinit(allocator);
        try std.testing.expectEqual(prefix.ports.ptr, result.ports.ptr);
        try std.testing.expect(prefix.nodes.items.ptr != result.nodes.items.ptr);
        break :blk result;
    };
    {
        defer composed.deinit(allocator);
        const retained = tracker.allocated_bytes - tracker.freed_bytes;
        try std.testing.expectEqual(@sizeOf(EffectSummary.InterfaceOwner) + @sizeOf(@TypeOf(ports)), retained);
        try std.testing.expectEqualDeep(storage, composed.ports[1]);
        const input = [_]EffectSummary.Value{ .{ .generation = .{ .invocation = 0, .name = 0 } }, .{ .boolean = false } };
        var output: [input.len]EffectSummary.Value = undefined;
        try std.testing.expectEqualDeep(EffectSummary.Outcome.normal, try composed.executeChecked(allocator, &.{ 0, 0 }, &input, &output, 1));
        try std.testing.expectEqual(@as(u64, 1), output[0].generation.invocation);
        try std.testing.expect(output[1].boolean);
    }
    try std.testing.expectEqual(tracker.allocated_bytes, tracker.freed_bytes);
}

test "sparse compositional graph projects a local control slot after loop closure" {
    const allocator = std.testing.allocator;
    const local: Property = .{ .region = 0, .kind = .local_control };
    const storage: Property = .{ .region = 0, .kind = .occupancy };
    const ports = [_]Property{ local, storage };

    var initialize: InstructionList = .{};
    defer initialize.deinit(allocator);
    try initialize.emit(allocator, local, .{ .set = true });
    var entry = try EffectSummary.publish(allocator, &initialize, &ports);
    defer entry.deinit(allocator);

    var update: InstructionList = .{};
    defer update.deinit(allocator);
    try update.emit(allocator, local, .{ .require = true });
    try update.emit(allocator, storage, .{ .set = true });
    try update.emit(allocator, local, .{ .set = false });
    var backedge = try EffectSummary.publishBlock(allocator, &update, &ports, 0);
    defer backedge.deinit(allocator);

    var condition: InstructionList = .{};
    defer condition.deinit(allocator);
    try condition.emit(allocator, local, .{ .require = false });
    var exit = try EffectSummary.publishBlock(allocator, &condition, &ports, 0);
    defer exit.deinit(allocator);

    const Edge = EffectSummary.FlowEdge;
    const flow = [_][]const Edge{
        &.{.{ .target = 1, .effect = &entry }},
        &.{ .{ .target = 1, .effect = &backedge }, .{ .target = 2, .effect = &exit } },
        &.{},
    };
    var closure = try EffectSummary.closeFlow(allocator, &ports, &flow, 0, 2);
    defer closure.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), closure.effects.items.len);
    // The local is in the suffix of the public interface after lowering.
    const ordered = [_]Property{ storage, local };
    var uninitialized = try backedge.rebind(allocator, &ordered, &.{ 1, 0 });
    defer uninitialized.deinit(allocator);
    const before_entry: EffectSummary.Closure = .{ .effects = .fromOwnedSlice((&uninitialized)[0..1]) };
    try std.testing.expectError(error.UninitializedLocalValue, before_entry.projectLocals(allocator, &.{storage}, 1));
    var initialized = try closure.effects.items[0].rebind(allocator, &ordered, &.{ 1, 0 });
    defer initialized.deinit(allocator);
    const after_entry: EffectSummary.Closure = .{ .effects = .fromOwnedSlice((&initialized)[0..1]) };
    var published = try after_entry.projectLocals(allocator, &.{storage}, 1);
    defer published.deinit(allocator);
    var output: [1]bool = undefined;
    try std.testing.expectEqual(null, published.effects.items[0].apply(&.{0}, &.{false}, &output));
    try std.testing.expect(output[0]);
}

test "sparse compositional graph factors complementary control exits" {
    const allocator = std.testing.allocator;
    const flag: Property = .{ .region = 0, .kind = .control };
    const storage: Property = .{ .region = 0, .kind = .occupancy };
    const authority: Property = .{ .region = 0, .kind = .authority };
    const ports = [_]Property{ flag, storage, authority };
    var branches: [2]EffectSummary = undefined;
    var initialized: usize = 0;
    defer for (branches[0..initialized]) |*branch| branch.deinit(allocator);
    for ([_]bool{ false, true }, &branches) |value, *branch| {
        var block: InstructionList = .{};
        defer block.deinit(allocator);
        try block.emit(allocator, authority, .{ .require = true });
        block.operations.items[0].diagnostic = @enumFromInt(17);
        try block.emit(allocator, flag, .{ .require = value });
        try block.emit(allocator, storage, .{ .set = value });
        branch.* = try EffectSummary.publishBlock(allocator, &block, &ports, 1);
        initialized += 1;
    }
    const Edge = EffectSummary.FlowEdge;
    const edges = [_][]const Edge{
        &.{ .{ .target = 1, .effect = &branches[0] }, .{ .target = 1, .effect = &branches[1] } },
        &.{},
    };
    var closure = try EffectSummary.closeFlow(allocator, &ports, &edges, 0, 1);
    defer closure.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), closure.effects.items.len);
    const combined = &closure.effects.items[0];
    for ([_]bool{ false, true }) |value| {
        var output: [3]bool = undefined;
        try std.testing.expectEqual(null, combined.apply(&.{ 0, 0, 0 }, &.{ value, !value, true }, &output));
        try std.testing.expectEqual([3]bool{ value, value, true }, output);
        try std.testing.expectEqual(@as(?DiagnosticId, @enumFromInt(17)), combined.apply(&.{ 0, 0, 0 }, &.{ value, !value, false }, &output));
        var bound = try combined.rebind(allocator, &.{ storage, authority }, &.{ EffectSummary.literalControlBinding(value), 0, 1 });
        defer bound.deinit(allocator);
        try std.testing.expectEqualDeep(EffectSummary.ExitLeaf{ .boolean = value }, bound.exitLeaf(0, &.{ 0, 1 }, null).?);
    }
}

test "sparse compositional graph subsumes a backedge with a stricter silent guard" {
    const allocator = std.testing.allocator;
    const flag: Property = .{ .region = 0, .kind = .local_control };
    var block: InstructionList = .{};
    defer block.deinit(allocator);
    try block.emit(allocator, flag, .{ .require = true });
    try block.emit(allocator, flag, .{ .set = true });
    var guarded = try EffectSummary.publishBlock(allocator, &block, &.{flag}, 0);
    defer guarded.deinit(allocator);
    const assignment: InstructionList = .{ .operations = .fromOwnedSlice(block.operations.items[1..]) };
    var unconditional = try EffectSummary.publishBlock(allocator, &assignment, &.{flag}, null);
    defer unconditional.deinit(allocator);

    var closure = try EffectSummary.closeIterations(allocator, &.{flag}, &.{ &unconditional, &guarded });
    defer closure.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), closure.effects.items.len);
    const candidate = [_]*const EffectSummary{ &closure.effects.items[0], &closure.effects.items[1] };
    try std.testing.expect(try EffectSummary.coversIterations(allocator, &.{ &unconditional, &guarded }, &candidate));

    block.operations.items[0].diagnostic = @enumFromInt(17);
    var checked = try EffectSummary.publishBlock(allocator, &block, &.{flag}, null);
    defer checked.deinit(allocator);
    try std.testing.expect(!try EffectSummary.coversIterations(allocator, &.{ &unconditional, &checked }, &candidate));
    var with_failure = try EffectSummary.closeIterations(allocator, &.{flag}, &.{ &unconditional, &checked });
    defer with_failure.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 3), with_failure.effects.items.len);
    var output: [1]bool = undefined;
    try std.testing.expectEqual(@as(?DiagnosticId, @enumFromInt(17)), with_failure.effects.items[2].apply(&.{0}, &.{false}, &output));
}

test "sparse compositional graph factors independent decisions before the next join" {
    const allocator = std.testing.allocator;
    const ports = [_]Property{
        .{ .region = 0, .kind = .control },
        .{ .region = 1, .kind = .control },
        .{ .region = 2, .kind = .occupancy },
        .{ .region = 3, .kind = .occupancy },
    };
    var branches: [4]EffectSummary = undefined;
    var initialized: usize = 0;
    defer for (branches[0..initialized]) |*branch| branch.deinit(allocator);
    for (&branches, 0..) |*branch, index| {
        const decision = index / 2;
        const value = index % 2 == 1;
        var block: InstructionList = .{};
        defer block.deinit(allocator);
        try block.emit(allocator, ports[decision], .{ .require = value });
        try block.emit(allocator, ports[2 + decision], .{ .set = value });
        branch.* = try EffectSummary.publishBlock(allocator, &block, &ports, 0);
        initialized += 1;
    }
    const Edge = EffectSummary.FlowEdge;
    const edges = [_][]const Edge{
        &.{ .{ .target = 1, .effect = &branches[0] }, .{ .target = 1, .effect = &branches[1] } },
        &.{ .{ .target = 2, .effect = &branches[2] }, .{ .target = 2, .effect = &branches[3] } },
        &.{},
    };
    var closure = try EffectSummary.closeFlow(allocator, &ports, &edges, 0, 2);
    defer closure.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), closure.effects.items.len);
    for ([_]bool{ false, true }) |first| {
        for ([_]bool{ false, true }) |second| {
            var output: [4]bool = undefined;
            try std.testing.expectEqual(null, closure.effects.items[0].apply(&.{ 0, 1, 2, 3 }, &.{ first, second, !first, !second }, &output));
            try std.testing.expectEqual([4]bool{ first, second, first, second }, output);
        }
    }
}

test "sparse compositional graph factors returning branches with ordered obligations" {
    const allocator = std.testing.allocator;
    const flag: Property = .{ .region = 0, .kind = .control };
    const storage: Property = .{ .region = 1, .kind = .occupancy };
    const generation: Property = .{ .region = 1, .kind = .generation };
    const snapshot: Property = .{ .region = 1, .kind = .generation_snapshot };
    const ports = [_]Property{ flag, storage, generation, snapshot };
    var branches: [2]EffectSummary = undefined;
    var initialized: usize = 0;
    defer for (branches[0..initialized]) |*branch| branch.deinit(allocator);
    for ([_]bool{ false, true }, &branches) |value, *branch| {
        var block: InstructionList = .{};
        defer block.deinit(allocator);
        try block.emit(allocator, flag, .{ .require = value });
        try block.emit(allocator, storage, .{ .require = value });
        block.operations.items[1].diagnostic = @enumFromInt(@as(u32, if (value) 4 else 3));
        if (value) try block.emitOperands(allocator, generation, generation, snapshot, .{ .require_identity = true });
        branch.* = try EffectSummary.publishBlock(allocator, &block, &ports, 0);
        initialized += 1;
    }

    const Edge = EffectSummary.FlowEdge;
    const edges = [_][]const Edge{ &.{
        .{ .target = 1, .effect = &branches[0] },
        .{ .target = 1, .effect = &branches[1] },
    }, &.{} };
    var closure = try EffectSummary.closeFlow(allocator, &ports, &edges, 0, 1);
    defer closure.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), closure.effects.items.len);
    const combined = &closure.effects.items[0];
    const current: EffectSummary.Value = .{ .generation = .{ .invocation = 0, .name = 1 } };
    const stale: EffectSummary.Value = .{ .generation = .{ .invocation = 0, .name = 0 } };
    const mapping = [_]u32{ 0, 1, 1, 1 };
    for ([_]bool{ false, true }, &branches) |control, *branch| {
        for ([_]bool{ false, true }) |occupied| {
            for ([_]EffectSummary.Value{ current, stale }) |observed| {
                const input = [_]EffectSummary.Value{ .{ .boolean = control }, .{ .boolean = occupied }, current, observed };
                var expected: [ports.len]EffectSummary.Value = undefined;
                var actual: [ports.len]EffectSummary.Value = undefined;
                const naive = try branch.executeChecked(allocator, &mapping, &input, &expected, 1);
                const factored = try combined.executeChecked(allocator, &mapping, &input, &actual, 1);
                try std.testing.expectEqualDeep(naive, factored);
                if (naive == .normal) try std.testing.expectEqualDeep(expected, actual);
            }
        }
        var bound = try combined.rebind(allocator, ports[1..], &.{ EffectSummary.literalControlBinding(control), 0, 1, 2 });
        defer bound.deinit(allocator);
        try std.testing.expectEqual(branch.checks.items.len - 1, bound.checks.items.len);
    }
}

test "sparse compositional graph factors custody transfer on a captured variant" {
    const allocator = std.testing.allocator;
    const tag: Property = .{ .region = 0, .kind = .variant_tag };
    const source: Property = .{ .region = 1, .kind = .value_custody };
    const destination: Property = .{ .region = 2, .kind = .value_custody };
    const ports = [_]Property{ tag, source, destination };

    var failure: InstructionList = .{};
    defer failure.deinit(allocator);
    try failure.emit(allocator, tag, .{ .require = false });
    var preserve = try EffectSummary.publishBlock(allocator, &failure, &ports, 0);
    defer preserve.deinit(allocator);

    var success: InstructionList = .{};
    defer success.deinit(allocator);
    try success.emit(allocator, tag, .{ .require = true });
    try success.emitFrom(allocator, destination, source, .move_linear);
    var transfer = try EffectSummary.publishBlock(allocator, &success, &ports, 0);
    defer transfer.deinit(allocator);

    const branches = [_]EffectSummary.FlowEdge{
        .{ .target = 1, .effect = &preserve },
        .{ .target = 1, .effect = &transfer },
    };
    var closure = try EffectSummary.closeFlow(allocator, &ports, &.{ &branches, &.{} }, 0, 1);
    defer closure.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), closure.effects.items.len);
    const combined = &closure.effects.items[0];
    const held: EffectSummary.Value = .{ .custody = 42 };
    const vacant: EffectSummary.Value = .{ .custody = null };
    const mapping = [_]u32{ 0, 1, 2 };
    for ([_]bool{ false, true }) |selected| {
        var capture: InstructionList = .{};
        defer capture.deinit(allocator);
        try capture.emit(allocator, tag, .{ .set = selected });
        var prefix = try EffectSummary.publish(allocator, &capture, &ports);
        defer prefix.deinit(allocator);
        var composed = try prefix.then(allocator, combined);
        defer composed.deinit(allocator);

        const entry = [_]EffectSummary.Value{ .{ .boolean = !selected }, held, vacant };
        const expected = [_]EffectSummary.Value{ .{ .boolean = selected }, if (selected) vacant else held, if (selected) held else vacant };
        var output: [ports.len]EffectSummary.Value = undefined;
        try std.testing.expectEqual(EffectSummary.Outcome.normal, try composed.executeChecked(allocator, &mapping, &entry, &output, 1));
        try std.testing.expectEqualDeep(expected, output);
    }
}

test "sparse compositional graph closes retries with custody and stale observations" {
    const allocator = std.testing.allocator;
    const occupied: Property = .{ .region = 0, .kind = .value_occupied };
    const source: Property = .{ .region = 0, .kind = .value_custody };
    const destination: Property = .{ .region = 1, .kind = .value_custody };
    const generation: Property = .{ .region = 2, .kind = .generation };
    const snapshot: Property = .{ .region = 2, .kind = .generation_snapshot };
    const ports = [_]Property{ occupied, source, destination, generation, snapshot };

    var commit: InstructionList = .{};
    defer commit.deinit(allocator);
    try commit.emit(allocator, occupied, .{ .require = true });
    try commit.emitFrom(allocator, destination, source, .move_linear);
    try commit.emit(allocator, occupied, .{ .set = false });
    try commit.emit(allocator, generation, .fresh);
    var success = try EffectSummary.publishBlock(allocator, &commit, &ports, 0);
    defer success.deinit(allocator);
    var retry = try EffectSummary.publishIdentity(allocator, &ports);
    defer retry.deinit(allocator);

    const arms = [_]*const EffectSummary{ &success, &retry };
    var closure = try EffectSummary.closeIterations(allocator, &ports, &arms);
    defer closure.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), closure.effects.items.len);
    try std.testing.expect(try EffectSummary.coversIterations(allocator, &arms, &.{ &closure.effects.items[0], &closure.effects.items[1] }));

    var read: InstructionList = .{};
    defer read.deinit(allocator);
    try read.emitOperands(allocator, generation, generation, snapshot, .{ .require_identity = true });
    var observation = try EffectSummary.publish(allocator, &read, &ports);
    defer observation.deinit(allocator);
    const held: EffectSummary.Value = .{ .custody = 42 };
    const vacant: EffectSummary.Value = .{ .custody = null };
    const observed: EffectSummary.Value = .{ .generation = .{ .invocation = 0, .name = 0 } };
    const entry = [_]EffectSummary.Value{ .{ .boolean = true }, held, vacant, observed, observed };
    const mapping = [_]u32{ 0, 0, 1, 2, 2 };
    for (closure.effects.items) |*alternative| {
        var output: [ports.len]EffectSummary.Value = undefined;
        try std.testing.expectEqual(EffectSummary.Outcome.normal, try alternative.executeChecked(allocator, &mapping, &entry, &output, 1));
        var after_read = try alternative.then(allocator, &observation);
        defer after_read.deinit(allocator);
        const outcome = after_read.checkEntry(&mapping, &entry, 1, null);
        if (alternative.identity) {
            try std.testing.expectEqualDeep(entry, output);
            try std.testing.expectEqual(EffectSummary.Outcome.normal, outcome);
        } else {
            try std.testing.expectEqualDeep(vacant, output[1]);
            try std.testing.expectEqualDeep(held, output[2]);
            try std.testing.expectEqualDeep(observed, output[4]);
            try std.testing.expectEqualDeep(EffectSummary.Outcome{ .failure = @enumFromInt(0) }, outcome);
        }
    }
}

test "sparse compositional graph reduces repeated decisions at the producer edge" {
    const allocator = std.testing.allocator;
    var builder: EffectSummary.Builder = .{};
    defer builder.effect.deinit(allocator);
    defer builder.interned.deinit(allocator);
    defer builder.uses.deinit(allocator);
    try builder.effect.nodes.appendSlice(allocator, &.{ .{ .constant = false }, .{ .constant = true } });
    const nested = try builder.intern(allocator, .{ .select = .{ .read = 0, .write = 1, .value = .yes, .fallback = .no } });
    const same = try builder.intern(allocator, .{ .select = .{ .read = 0, .write = 1, .value = nested, .fallback = .no } });
    try std.testing.expectEqual(nested, same);
    const eliminated = try builder.intern(allocator, .{ .select = .{ .read = 0, .write = 1, .value = .no, .fallback = nested } });
    try std.testing.expectEqual(EffectSummary.Id.no, eliminated);
    try std.testing.expectEqual(@as(usize, 3), builder.effect.nodes.items.len);
}

test "sparse compositional graph trims a dead consumer chain without renumbering live roots" {
    const allocator = std.testing.allocator;
    var builder: EffectSummary.Builder = .{};
    defer builder.effect.deinit(allocator);
    defer builder.interned.deinit(allocator);
    defer builder.uses.deinit(allocator);
    try builder.effect.nodes.appendSlice(allocator, &.{ .{ .constant = false }, .{ .constant = true } });
    const output = try builder.intern(allocator, .{ .input = 0 });
    try builder.appendOutput(allocator, output);
    const dead = try builder.intern(allocator, .{ .input = 1 });
    var tail = dead;
    for (2..4098) |port| {
        tail = try builder.intern(allocator, .{ .select = .{
            .read = 0,
            .write = @intCast(port),
            .value = tail,
            .fallback = output,
        } });
    }
    const indexed = @intFromEnum(output);
    const head = builder.uses.items[indexed].first;
    try std.testing.expectEqual(tail, head.consumer());
    const previous_consumer = builder.link(head).next;
    try std.testing.expectEqual(head, builder.link(previous_consumer).previous);
    const term_count = builder.effect.nodes.items.len;
    try std.testing.expect(term_count > 4096);
    try builder.collect(allocator);
    try std.testing.expectEqual(@as(usize, 3), builder.effect.nodes.capacity);
    try std.testing.expectEqual(EffectSummary.Id.no, builder.unreferenced);
    try std.testing.expectEqual(@as(usize, 3), builder.effect.nodes.items.len);
    try std.testing.expectEqual(EffectSummary.Builder.Edge.none, builder.uses.items[indexed].first);
    try std.testing.expectEqual(output, builder.effect.outputs.items[0]);
}

test "sparse compositional graph indexes the interface once for multiple instruction streams" {
    const allocator = std.testing.allocator;
    var tracker = std.testing.FailingAllocator.init(allocator, .{});
    const owner = tracker.allocator();
    {
        const port: Property = .{ .region = 0, .kind = .local_control };
        var interface = try EffectSummary.publishIdentity(owner, &.{port});
        defer interface.deinit(owner);
        try std.testing.expect(interface.interface_owner.?.coordinates == null);
        const allocated_before = tracker.allocated_bytes;
        for ([_]bool{ true, false }, 0..) |value, index| {
            const instruction: elementary.Instruction = .{ .operation = .{ .property = .{
                .target = port,
                .action = .{ .set = value },
            } } };
            var stream: elementary.Instruction.Cursor = .{ .remaining = &.{instruction} };
            const old = tracker.allocated_bytes;
            var edge = try interface.publishOnInterface(allocator, &stream);
            defer edge.deinit(allocator);
            if (index == 0) {
                try std.testing.expect(tracker.allocated_bytes > allocated_before);
            } else {
                try std.testing.expectEqual(old, tracker.allocated_bytes);
            }
            try std.testing.expectEqualDeep(EffectSummary.ExitLeaf{ .boolean = value }, edge.exitLeaf(0, &.{0}, null).?);
        }
        const freed_before = tracker.freed_bytes;
        interface.releaseInstructionIndex();
        try std.testing.expect(interface.interface_owner.?.coordinates == null);
        try std.testing.expect(tracker.freed_bytes > freed_before);
    }
    try std.testing.expectEqual(tracker.allocated_bytes, tracker.freed_bytes);
}

test "sparse compositional graph connects a copied input to every consumer" {
    const allocator = std.testing.allocator;
    var source: EffectSummary.Builder = .{};
    defer source.effect.deinit(allocator);
    defer source.uses.deinit(allocator);
    defer source.interned.deinit(allocator);
    try source.effect.nodes.appendSlice(allocator, &.{ .{ .constant = false }, .{ .constant = true } });
    const input = try source.intern(allocator, .{ .input = 0 });
    const generation = try source.fresh(allocator);
    const left = try source.intern(allocator, .{ .select = .{ .read = 0, .write = 1, .value = input, .fallback = generation } });
    const right = try source.intern(allocator, .{ .select = .{ .read = 0, .write = 2, .value = generation, .fallback = input } });

    var target: EffectSummary.Builder = .{};
    defer target.effect.deinit(allocator);
    defer target.uses.deinit(allocator);
    defer target.interned.deinit(allocator);
    try target.effect.nodes.appendSlice(allocator, &.{ .{ .constant = false }, .{ .constant = true } });
    const prior_generation = try target.fresh(allocator);
    var copy = try target.copyTerms(allocator, &source.effect, null, source.effect.outputs.items, null, null);
    defer copy.deinit(allocator);
    try copy.connectInput(&target, allocator, input, prior_generation);
    try std.testing.expectEqual(@as(usize, 2), try copy.reduce(&target, allocator));
    try std.testing.expectEqual(prior_generation, target.effect.nodes.items[@intFromEnum(copy.translate(left))].select.value);
    try std.testing.expectEqual(prior_generation, target.effect.nodes.items[@intFromEnum(copy.translate(right))].select.fallback);
    try std.testing.expectEqual(input, source.effect.nodes.items[@intFromEnum(left)].select.value);
    try target.appendOutput(allocator, copy.translate(left));
    try target.appendOutput(allocator, copy.translate(right));
    const published = try target.seal(allocator);
    try std.testing.expectEqual(@as(usize, 6), published.nodes.items.len);
    try std.testing.expect(published.nodes.items[2].fresh != published.nodes.items[3].fresh);
}

test "sparse compositional graph reduces a cascade from its copied boundary" {
    const allocator = std.testing.allocator;
    var source: EffectSummary.Builder = .{};
    defer source.effect.deinit(allocator);
    defer source.uses.deinit(allocator);
    defer source.interned.deinit(allocator);
    try source.effect.nodes.appendSlice(allocator, &.{ .{ .constant = false }, .{ .constant = true } });
    const input = try source.intern(allocator, .{ .input = 0 });
    for (1..1025) |port| _ = try source.intern(allocator, .{ .input = @intCast(port) });
    const inner = try source.intern(allocator, .{ .select = .{ .read = 0, .write = 1, .value = .yes, .fallback = input } });
    const outer = try source.intern(allocator, .{ .select = .{ .read = 0, .write = 2, .value = inner, .fallback = .yes } });

    var target: EffectSummary.Builder = .{};
    defer target.effect.deinit(allocator);
    defer target.uses.deinit(allocator);
    defer target.interned.deinit(allocator);
    try target.effect.nodes.appendSlice(allocator, &.{ .{ .constant = false }, .{ .constant = true } });
    var copy = try target.copyTerms(allocator, &source.effect, null, source.effect.outputs.items, null, null);
    defer copy.deinit(allocator);
    try copy.connectInput(&target, allocator, input, .yes);
    try std.testing.expectEqual(@as(usize, 2), try copy.reduce(&target, allocator));
    try std.testing.expectEqual(EffectSummary.Id.yes, copy.root(outer));
    try std.testing.expectEqual(EffectSummary.Id.yes, copy.root(input));
    try target.appendOutput(allocator, copy.root(outer));
    for (3..1027) |index| try target.appendOutput(allocator, copy.root(@enumFromInt(index)));
    const publication = try target.seal(allocator);
    try std.testing.expectEqual(@as(usize, 1026), publication.nodes.items.len);
}

test "sparse compositional graph reduces copied alias and control predicates after binding" {
    const allocator = std.testing.allocator;
    var source: EffectSummary.Builder = .{};
    defer source.effect.deinit(allocator);
    defer source.uses.deinit(allocator);
    defer source.interned.deinit(allocator);
    try source.effect.nodes.appendSlice(allocator, &.{ .{ .constant = false }, .{ .constant = true } });
    const guard = try source.intern(allocator, .{ .input = 2 });
    const alias = try source.intern(allocator, .{ .select = .{ .read = 0, .write = 1, .value = .yes, .fallback = .no } });
    const control = try source.intern(allocator, .{ .select = .{ .read = 2, .write = 2, .control = true, .value = .no, .fallback = alias } });

    var target: EffectSummary.Builder = .{};
    defer target.effect.deinit(allocator);
    defer target.uses.deinit(allocator);
    defer target.interned.deinit(allocator);
    try target.effect.nodes.appendSlice(allocator, &.{ .{ .constant = false }, .{ .constant = true } });
    var copy = try target.copyTerms(allocator, &source.effect, &.{ 0, 0, EffectSummary.literalControlBinding(false) }, null, null, null);
    defer copy.deinit(allocator);
    try copy.connectEntries(&target, allocator, null);
    try std.testing.expectEqual(@as(usize, 2), try copy.reduce(&target, allocator));
    try std.testing.expectEqual(EffectSummary.Id.yes, copy.root(control));
    try std.testing.expectEqual(EffectSummary.Id.no, copy.root(guard));
    try target.appendOutput(allocator, copy.root(control));
    const publication = try target.seal(allocator);
    try std.testing.expectEqual(@as(usize, 2), publication.nodes.items.len);
}

test "sparse compositional graph checks a copied caller control before publishing outputs" {
    const allocator = std.testing.allocator;
    const origin: DiagnosticId = @enumFromInt(17);
    var caller: EffectSummary = .{};
    defer caller.deinit(allocator);
    try caller.nodes.appendSlice(allocator, &.{ .{ .constant = false }, .{ .constant = true } });
    try caller.outputs.append(allocator, .no);

    var callee: EffectSummary.Builder = .{};
    defer callee.effect.deinit(allocator);
    defer callee.uses.deinit(allocator);
    defer callee.interned.deinit(allocator);
    try callee.effect.nodes.appendSlice(allocator, caller.nodes.items);
    const guard = try callee.intern(allocator, .{ .select = .{
        .read = 0,
        .write = 0,
        .control = true,
        .value = .yes,
        .fallback = .no,
    } });
    try callee.appendCheck(allocator, .{ .operand = guard, .expected = true, .origin = origin });
    try callee.appendCheck(allocator, .{ .operand = .no, .expected = true, .origin = @enumFromInt(18) });

    var target: EffectSummary.Builder = .{};
    defer target.effect.deinit(allocator);
    defer target.uses.deinit(allocator);
    defer target.interned.deinit(allocator);
    defer target.passed.deinit(allocator);
    try target.effect.nodes.appendSlice(allocator, caller.nodes.items);
    var copy = try target.copyTerms(allocator, &callee.effect, null, caller.outputs.items, null, null);
    defer copy.deinit(allocator);
    _ = try copy.reduce(&target, allocator);
    try std.testing.expect(!try copy.recordChecks(&target, allocator, &callee.effect, .{}));
    const publication = try target.sealTerminal(allocator);
    try std.testing.expectEqual(@as(usize, 1), publication.checks.items.len);
    try std.testing.expectEqual(origin, publication.checks.items[0].origin.?);
    try std.testing.expectEqual(@as(usize, 2), publication.nodes.items.len);
}

test "sparse compositional graph reduces repeated predicates across intervening decisions" {
    const allocator = std.testing.allocator;
    var source: EffectSummary.Builder = .{};
    defer source.effect.deinit(allocator);
    defer source.uses.deinit(allocator);
    defer source.interned.deinit(allocator);
    try source.effect.nodes.appendSlice(allocator, &.{ .{ .constant = false }, .{ .constant = true } });
    const input = try source.intern(allocator, .{ .input = 2 });
    const on_no = try source.intern(allocator, .{ .select = .{ .read = 2, .write = 0, .value = .no, .fallback = input } });
    const output = try source.intern(allocator, .{ .select = .{ .read = 2, .write = 1, .value = .yes, .fallback = on_no } });

    var target: EffectSummary.Builder = .{};
    defer target.effect.deinit(allocator);
    defer target.uses.deinit(allocator);
    defer target.interned.deinit(allocator);
    try target.effect.nodes.appendSlice(allocator, source.effect.nodes.items[0..2]);
    var first = try target.copyTerms(allocator, &source.effect, null, null, null, null);
    defer first.deinit(allocator);
    var second = try target.copyTerms(allocator, &source.effect, null, source.effect.outputs.items, null, null);
    defer second.deinit(allocator);
    try second.connectInput(&target, allocator, input, first.root(output));
    _ = try second.reduce(&target, allocator);
    try target.appendOutput(allocator, second.root(output));
    const publication = try target.seal(allocator);
    try std.testing.expectEqualSlices(EffectSummary.Node, source.effect.nodes.items, publication.nodes.items);
}

test "sparse compositional graph skips branches without the assumed predicate" {
    const allocator = std.testing.allocator;
    var builder: EffectSummary.Builder = .{};
    defer builder.effect.deinit(allocator);
    defer builder.uses.deinit(allocator);
    try builder.effect.nodes.appendSlice(allocator, &.{ .{ .constant = false }, .{ .constant = true } });
    const requested = EffectSummary.relationKey(0, 1, .identity);
    var port: u32 = 2;
    while (EffectSummary.Builder.predicateBit(EffectSummary.relationKey(0, port, .identity)) ==
        EffectSummary.Builder.predicateBit(requested)) : (port += 1)
    {}
    var root: EffectSummary.Id = .no;
    for (0..4096) |_| root = try builder.appendTerm(allocator, .{ .select = .{
        .read = 0,
        .write = port,
        .value = .yes,
        .fallback = root,
    } });
    var no_allocations = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    try std.testing.expectEqual(root, try builder.restrictDecision(no_allocations.allocator(), root, requested, false));
}

test "sparse compositional graph keeps producers before consumers after binding" {
    const allocator = std.testing.allocator;
    var source: EffectSummary.Builder = .{};
    defer source.effect.deinit(allocator);
    defer source.uses.deinit(allocator);
    defer source.interned.deinit(allocator);
    try source.effect.nodes.appendSlice(allocator, &.{ .{ .constant = false }, .{ .constant = true } });
    const input = try source.intern(allocator, .{ .input = 0 });
    const producer = try source.intern(allocator, .{ .select = .{
        .read = 0,
        .write = 1,
        .value = input,
        .fallback = .no,
    } });
    const consumer = try source.intern(allocator, .{ .select = .{
        .read = 0,
        .write = 2,
        .value = producer,
        .fallback = .no,
    } });
    const duplicate = try source.intern(allocator, .{ .select = .{
        .read = 0,
        .write = 1,
        .value = .yes,
        .fallback = .no,
    } });

    const later_consumer = try source.intern(allocator, .{ .select = .{
        .read = 0,
        .write = 2,
        .value = duplicate,
        .fallback = .no,
    } });

    var target: EffectSummary.Builder = .{};
    defer target.effect.deinit(allocator);
    defer target.uses.deinit(allocator);
    defer target.interned.deinit(allocator);
    try target.effect.nodes.appendSlice(allocator, source.effect.nodes.items[0..2]);
    var copy = try target.copyTerms(allocator, &source.effect, null, source.effect.outputs.items, null, null);
    defer copy.deinit(allocator);
    try copy.connectInput(&target, allocator, input, .yes);
    try std.testing.expectEqual(@as(usize, 3), try copy.reduce(&target, allocator));
    const output = copy.root(consumer);
    try std.testing.expectEqual(copy.root(producer), target.effect.nodes.items[@intFromEnum(output)].select.value);
    try std.testing.expect(@intFromEnum(copy.root(producer)) < @intFromEnum(output));
    try std.testing.expectEqual(copy.root(producer), copy.root(duplicate));
    try std.testing.expectEqual(output, copy.root(later_consumer));
    try target.appendOutput(allocator, output);
    try target.appendOutput(allocator, copy.root(later_consumer));
    const publication = try target.seal(allocator);
    try std.testing.expectEqual(@as(usize, 4), publication.nodes.items.len);
}

test "compositional framing retains every reflected writer until caller substitution" {
    const a = std.testing.allocator;
    const ports = [_]Property{
        .{ .region = 0, .kind = .authority },
        .{ .region = 1, .kind = .authority },
        .{ .region = 2, .kind = .authority },
        .{ .region = 0, .kind = .generation },
        .{ .region = 1, .kind = .generation },
        .{ .region = 2, .kind = .generation },
    };
    var writes: InstructionList = .{};
    defer writes.deinit(a);
    try writes.emit(a, ports[0], .{ .set = false });
    try writes.emit(a, ports[1], .{ .set = false });
    var original = try EffectSummary.publish(a, &writes, &ports);
    defer original.deinit(a);
    const closure: EffectSummary.Closure = .{ .effects = .fromOwnedSlice((&original)[0..1]) };
    const conflict: DiagnosticId = @enumFromInt(17);
    const protect: EffectSummary.BoundaryOutput = .{ .preserve = conflict };
    // The writer itself cannot be projected away as if it were an alias.
    try std.testing.expectError(error.ObservableInput, closure.projectBoundary(a, &ports, ports.len, &.{protect}));
    var published = try closure.projectBoundary(a, &ports, ports.len, &.{ .publish, .publish, protect });
    defer published.deinit(a);
    const effect = &published.effects.items[0];
    try std.testing.expect(effect.exitForwardsEntry(2));
    // Discard the unused write grant of the read-only place. Its
    // identity must still select both separation obligations.
    const narrow = ports[0..2].* ++ ports[3..].*;
    var reader = try published.projectUnusedInputs(a, &narrow);
    defer reader.deinit(a);
    var wrapper = try reader.effects.items[0].rebind(a, &ports, &.{ 2, 0, 5, 3, 4 });
    defer wrapper.deinit(a);
    const grant: EffectSummary.Value = .{ .boolean = true };
    const generation: EffectSummary.Value = .{ .generation = .{ .invocation = 0, .name = 1 } };
    const entry = [_]EffectSummary.Value{ grant, grant, grant, generation, generation, generation };
    var exit: [ports.len]EffectSummary.Value = undefined;
    for (0..27) |i| {
        const mapping = [_]u32{ @intCast(i % 3), @intCast(i / 3 % 3), @intCast(i / 9) };
        const separate = mapping[1] != mapping[0] and mapping[1] != mapping[2];
        const expected: EffectSummary.Outcome = if (separate) .normal else .{ .failure = conflict };
        try std.testing.expectEqualDeep(expected, try wrapper.executeChecked(a, &(mapping ** 2), &entry, &exit, 1));
        if (separate) {
            try std.testing.expect(!exit[0].boolean);
            try std.testing.expect(exit[1].boolean);
            try std.testing.expect(!exit[2].boolean);
        }
    }
}

test "sparse compositional graph renews only the selected observation of aliased storage" {
    const allocator = std.testing.allocator;
    const generation: Property = .{ .region = 0, .kind = .generation };
    const selected: Property = .{ .region = 0, .kind = .generation_snapshot };
    const alias_generation: Property = .{ .region = 1, .kind = .generation };
    const other: Property = .{ .region = 1, .kind = .generation_snapshot };
    const ports = [_]Property{ generation, selected, alias_generation, other };

    var instructions: InstructionList = .{};
    defer instructions.deinit(allocator);
    try instructions.emitFrom(allocator, selected, generation, .copy);
    var direct = try EffectSummary.publish(allocator, &instructions, &ports);
    defer direct.deinit(allocator);
    var narrow = try EffectSummary.publish(allocator, &instructions, ports[0..2]);
    defer narrow.deinit(allocator);
    var split = try narrow.rebind(allocator, &ports, &.{ 0, 3 });
    defer split.deinit(allocator);
    var rebound = try narrow.rebind(allocator, &ports, &.{ 0, 1 });
    defer rebound.deinit(allocator);

    const now: EffectSummary.Value = .{ .generation = .{ .invocation = 0, .name = 1 } };
    const stale: EffectSummary.Value = .{ .generation = .{ .invocation = 0, .name = 2 } };
    const older: EffectSummary.Value = .{ .generation = .{ .invocation = 0, .name = 3 } };
    const entry = [_]EffectSummary.Value{ now, stale, now, older };
    var split_exit: [entry.len]EffectSummary.Value = undefined;
    try std.testing.expectEqualDeep(EffectSummary.Outcome.normal, try split.executeChecked(allocator, &.{ 0, 0, 0, 0 }, &entry, &split_exit, 1));
    try std.testing.expectEqualDeep([_]EffectSummary.Value{ now, stale, now, now }, split_exit);
    const closure: EffectSummary.Closure = .{ .effects = .fromOwnedSlice((&direct)[0..1]) };
    var framed = try closure.projectBoundary(allocator, &ports, ports.len, &.{ .publish, .private_snapshot });
    defer framed.deinit(allocator);
    try std.testing.expectEqualDeep(EffectSummary.Outcome.normal, try framed.effects.items[0].executeChecked(allocator, &.{ 0, 0, 0, 0 }, &entry, &split_exit, 1));
    try std.testing.expectEqualDeep(entry, split_exit);

    for ([_]*const EffectSummary{ &direct, &rebound }) |effect| {
        var exit: [entry.len]EffectSummary.Value = undefined;
        try std.testing.expectError(error.InvalidInterface, effect.executeChecked(allocator, &.{ 0, 1, 0, 0 }, &entry, &exit, 1));
        try std.testing.expectEqualDeep(EffectSummary.Outcome.normal, try effect.executeChecked(allocator, &.{ 0, 0, 0, 0 }, &entry, &exit, 1));
        try std.testing.expectEqualDeep([_]EffectSummary.Value{ now, now, now, older }, exit);
    }
}

test "sparse compositional graph preserves diagnostics before explicit divergence" {
    const allocator = std.testing.allocator;
    const port: Property = .{ .region = 0, .kind = .occupancy };
    var diverging: EffectSummary = .{ .ports = try allocator.dupe(Property, &.{port}), .has_normal_exit = false };
    defer diverging.deinit(allocator);
    try diverging.nodes.appendSlice(allocator, &.{ .{ .constant = false }, .{ .constant = true }, .{ .input = 0 } });
    try diverging.checks.append(allocator, .{ .operand = @enumFromInt(2), .expected = true, .origin = @enumFromInt(17) });
    var bound = try diverging.rebind(allocator, &.{ port, .{ .region = 1, .kind = .occupancy } }, &.{0});
    defer bound.deinit(allocator);
    try std.testing.expect(!bound.has_normal_exit);
    try std.testing.expectEqual(null, try bound.exitExposesBacking(allocator, 0, 1));
    try std.testing.expect(try bound.exitProvesVacantCustody(allocator, 0, 1));
    try std.testing.expectEqual(@as(usize, 0), bound.outputs.items.len);
    try std.testing.expectEqualDeep(EffectSummary.Outcome{ .failure = @enumFromInt(17) }, bound.checkEntry(&.{ 0, 1 }, &[_]bool{ false, false }, 0, null));
    try std.testing.expectEqualDeep(EffectSummary.Outcome.disabled, bound.checkEntry(&.{ 0, 1 }, &[_]bool{ true, false }, 0, null));
}

test "sparse compositional graph projects a local generation snapshot" {
    const allocator = std.testing.allocator;
    const generation: Property = .{ .region = 0, .kind = .generation };
    const observed: Property = .{ .region = 0, .kind = .generation_snapshot };
    const saved: Property = .{ .region = 1, .kind = .generation_snapshot };
    const ports = [_]Property{ generation, observed, saved };
    var instructions: InstructionList = .{};
    defer instructions.deinit(allocator);
    try instructions.emitOperands(allocator, saved, saved, observed, .{ .require_identity = true });
    var unchecked = try EffectSummary.publish(allocator, &instructions, &ports);
    defer unchecked.deinit(allocator);
    const before: EffectSummary.Closure = .{ .effects = .fromOwnedSlice((&unchecked)[0..1]) };
    try std.testing.expectError(error.UninitializedLocalValue, before.projectLocals(allocator, ports[0..2], 2));

    instructions.operations.clearRetainingCapacity();
    try instructions.emitFrom(allocator, saved, generation, .copy);
    try instructions.emit(allocator, generation, .fresh);
    try instructions.emitOperands(allocator, saved, saved, observed, .{ .require_identity = true });
    var captured = try EffectSummary.publish(allocator, &instructions, &ports);
    defer captured.deinit(allocator);
    const after: EffectSummary.Closure = .{ .effects = .fromOwnedSlice((&captured)[0..1]) };
    var result = try after.projectLocals(allocator, ports[0..2], 2);
    defer result.deinit(allocator);
    const effect = &result.effects.items[0];
    try std.testing.expectEqualSlices(Property, ports[0..2], effect.ports);
    const now: EffectSummary.Value = .{ .generation = .{ .invocation = 0, .name = 1 } };
    const stale: EffectSummary.Value = .{ .generation = .{ .invocation = 0, .name = 2 } };
    var output: [2]EffectSummary.Value = undefined;
    try std.testing.expectEqualDeep(EffectSummary.Outcome.normal, try effect.executeChecked(allocator, &.{ 0, 0 }, &.{ now, now }, &output, 1));
    try std.testing.expectEqual(@as(u64, 1), output[0].generation.invocation);
    try std.testing.expectEqualDeep(now, output[1]);
    try std.testing.expectEqualDeep(EffectSummary.Outcome{ .failure = @enumFromInt(2) }, try effect.executeChecked(allocator, &.{ 0, 0 }, &.{ now, stale }, &output, 1));
}

test "sparse compositional graph joins observation exports bound to the same argument" {
    const allocator = std.testing.allocator;
    const generation: Property = .{ .region = 0, .kind = .generation };
    const selected: Property = .{ .region = 0, .kind = .generation_snapshot };
    const forwarded: Property = .{ .region = 1, .kind = .generation_snapshot };
    const ports = [_]Property{ generation, selected, forwarded };
    var instructions: InstructionList = .{};
    defer instructions.deinit(allocator);
    try instructions.emitFrom(allocator, selected, generation, .copy);
    var transfer = try EffectSummary.publish(allocator, &instructions, &ports);
    defer transfer.deinit(allocator);
    var result = try transfer.rebind(allocator, ports[0..2], &.{ 0, 1, 1 });
    defer result.deinit(allocator);

    const now: EffectSummary.Value = .{ .generation = .{ .invocation = 0, .name = 1 } };
    const stale: EffectSummary.Value = .{ .generation = .{ .invocation = 0, .name = 2 } };
    var output: [2]EffectSummary.Value = undefined;
    try std.testing.expectEqualDeep(EffectSummary.Outcome.normal, try result.executeChecked(allocator, &.{ 0, 0 }, &.{ now, stale }, &output, 1));
    try std.testing.expectEqualDeep([_]EffectSummary.Value{ now, now }, output);

    // Formal snapshots remain separate inside the callee even when
    // they are initialized from one caller observation.
    try instructions.emitOperands(allocator, generation, generation, forwarded, .{ .require_identity = true });
    var checking = try EffectSummary.publish(allocator, &instructions, &ports);
    defer checking.deinit(allocator);
    var checked = try checking.rebind(allocator, ports[0..2], &.{ 0, 1, 1 });
    defer checked.deinit(allocator);
    try std.testing.expectEqualDeep(EffectSummary.Outcome{ .failure = @enumFromInt(1) }, try checked.executeChecked(allocator, &.{ 0, 0 }, &.{ now, stale }, &output, 1));
    _ = instructions.operations.pop();

    try instructions.emit(allocator, generation, .fresh);
    try instructions.emitFrom(allocator, forwarded, generation, .copy);
    var competing = try EffectSummary.publish(allocator, &instructions, &ports);
    defer competing.deinit(allocator);
    try std.testing.expectError(error.ConflictingObservationUpdates, competing.rebind(allocator, ports[0..2], &.{ 0, 1, 1 }));
}

test "sparse compositional graph keeps distinct snapshots after proving storage identity" {
    const allocator = std.testing.allocator;
    const left: Property = .{ .region = 0, .kind = .occupancy };
    const right: Property = .{ .region = 1, .kind = .occupancy };
    const first: Property = .{ .region = 0, .kind = .generation_snapshot };
    const second: Property = .{ .region = 1, .kind = .generation_snapshot };
    const ports = [_]Property{ left, right, first, second };
    var instructions: InstructionList = .{};
    defer instructions.deinit(allocator);
    try instructions.emit(allocator, right, .{ .require = false });
    try instructions.emit(allocator, left, .{ .set = true });
    // The second read can succeed only when the two places are identical.
    try instructions.emit(allocator, right, .{ .require = true });
    try instructions.emitOperands(allocator, first, first, second, .{ .require_identity = true });
    var body = try EffectSummary.publish(allocator, &instructions, &ports);
    defer body.deinit(allocator);

    var loop = try EffectSummary.closeLoop(allocator, &ports, &.{&body}, &.{});
    defer loop.deinit(allocator);
    const vacant: EffectSummary.Value = .{ .boolean = false };
    const now: EffectSummary.Value = .{ .generation = .{ .invocation = 0, .name = 1 } };
    const stale: EffectSummary.Value = .{ .generation = .{ .invocation = 0, .name = 2 } };
    var reached = false;
    for (loop.effects.items) |*effect| {
        var output: [4]EffectSummary.Value = undefined;
        switch (try effect.executeChecked(allocator, &.{ 0, 0, 0, 0 }, &.{ vacant, vacant, now, stale }, &output, 1)) {
            .failure => |origin| {
                try std.testing.expectEqual(@as(DiagnosticId, @enumFromInt(3)), origin);
                reached = true;
            },
            .disabled => {},
            .normal => return error.UnexpectedNormalExit,
        }
    }
    try std.testing.expect(reached);
}

test "sparse compositional graph merges repeated argument updates proved equal by entry checks" {
    const allocator = std.testing.allocator;
    const generation: Property = .{ .region = 0, .kind = .generation };
    const other_generation: Property = .{ .region = 1, .kind = .generation };
    const selected: Property = .{ .region = 0, .kind = .generation_snapshot };
    const forwarded: Property = .{ .region = 1, .kind = .generation_snapshot };
    const ports = [_]Property{ generation, other_generation, selected, forwarded };
    var instructions: InstructionList = .{};
    defer instructions.deinit(allocator);
    try instructions.emitOperands(allocator, generation, generation, other_generation, .{ .require_identity = true });
    try instructions.emitFrom(allocator, selected, generation, .copy);
    try instructions.emitFrom(allocator, forwarded, other_generation, .copy);
    var transfer = try EffectSummary.publish(allocator, &instructions, &ports);
    defer transfer.deinit(allocator);
    var result = try transfer.rebind(allocator, ports[0..3], &.{ 0, 1, 2, 2 });
    defer result.deinit(allocator);

    const now: EffectSummary.Value = .{ .generation = .{ .invocation = 0, .name = 1 } };
    const stale: EffectSummary.Value = .{ .generation = .{ .invocation = 0, .name = 2 } };
    var output: [3]EffectSummary.Value = undefined;
    try std.testing.expectEqualDeep(EffectSummary.Outcome.normal, try result.executeChecked(allocator, &.{ 0, 1, 0 }, &.{ now, now, stale }, &output, 1));
    try std.testing.expectEqualDeep([_]EffectSummary.Value{ now, now, now }, output);
    try std.testing.expectEqualDeep(EffectSummary.Outcome{ .failure = @enumFromInt(0) }, try result.executeChecked(allocator, &.{ 0, 1, 0 }, &.{ now, stale, stale }, &output, 1));
}

test "sparse compositional graph composes identity obligations on returned reference origins" {
    const allocator = std.testing.allocator;
    const source: Property = .{ .region = 0, .kind = .reference_origin };
    const other: Property = .{ .region = 1, .kind = .reference_origin };
    const result: Property = .{ .region = 2, .kind = .reference_origin };
    const ports = [_]Property{ source, other, result };

    var copy: InstructionList = .{};
    defer copy.deinit(allocator);
    try copy.emitFrom(allocator, result, source, .copy);
    var producer = try EffectSummary.publish(allocator, &copy, &ports);
    defer producer.deinit(allocator);

    var checks: InstructionList = .{};
    defer checks.deinit(allocator);
    try checks.emitOperands(allocator, result, result, source, .{ .require_identity = true });
    try checks.emitOperands(allocator, result, result, other, .{ .require_identity = true });
    var consumer = try EffectSummary.publish(allocator, &checks, &ports);
    defer consumer.deinit(allocator);
    var composed = try producer.then(allocator, &consumer);
    defer composed.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), composed.checks.items.len);

    const origin: EffectSummary.Value = .{ .reference_origin = 7 };
    const distinct: EffectSummary.Value = .{ .reference_origin = 8 };
    var output: [3]EffectSummary.Value = undefined;
    try std.testing.expectEqualDeep(EffectSummary.Outcome.normal, try composed.executeChecked(allocator, &.{ 0, 1, 2 }, &.{ origin, origin, distinct }, &output, 1));
    try std.testing.expectEqualDeep(origin, output[2]);
    try std.testing.expectEqualDeep(EffectSummary.Outcome{ .failure = @enumFromInt(1) }, try composed.executeChecked(allocator, &.{ 0, 1, 2 }, &.{ origin, distinct, distinct }, &output, 1));
}

test "compositional opaque binding admits absence without proving unconditional identity" {
    const allocator = std.testing.allocator;
    const ports = [_]Property{
        .{ .region = 0, .kind = .reference_origin },
        .{ .region = 0, .kind = .generation_snapshot },
        .{ .region = 1, .kind = .reference_origin },
        .{ .region = 1, .kind = .generation_snapshot },
    };
    var builder = try EffectSummary.Builder.init(allocator, &ports, null);
    defer builder.deinitScratch(allocator);
    var coordinates = try EffectSummary.indexPorts(allocator, &ports);
    defer coordinates.deinit(allocator);
    const actual = try EffectSummary.Observation.load(&builder, allocator, &coordinates, .stored(1));
    try std.testing.expect(try actual.match(&builder, allocator, &coordinates, 0, &.{
        .target = 0,
        .bind_vacant = true,
        .diagnostic = @enumFromInt(0),
    }));
    for ([_]EffectSummary.Id{ actual.origin, actual.snapshot, actual.origin, actual.snapshot }) |id|
        try builder.appendOutput(allocator, id);
    var bind = try builder.seal(allocator);
    defer bind.deinit(allocator);
    try std.testing.expect(!bind.exitPreservesEntryIdentity(0));
    try std.testing.expect(!bind.exitPreservesEntryIdentity(1));
    var twice = try bind.then(allocator, &bind);
    defer twice.deinit(allocator);
    try std.testing.expect(try bind.sameEffect(allocator, &twice));

    // A caller can supply either no binding or any of four pairs.
    // The generation and the location must both match when present.
    for (0..5) |before| for (0..4) |after| {
        const input = [_]EffectSummary.Value{
            if (before == 4) .absent_observation else .{ .reference_origin = @intCast(before / 2) },
            if (before == 4) .absent_observation else .{ .generation = .{ .invocation = 0, .name = before % 2 } },
            .{ .reference_origin = @intCast(after / 2) },
            .{ .generation = .{ .invocation = 0, .name = after % 2 } },
        };
        var output: [4]EffectSummary.Value = undefined;
        const outcome = try twice.executeChecked(allocator, &.{ 0, 0, 1, 1 }, &input, &output, 1);
        if (before == 4 or before == after) {
            try std.testing.expectEqual(.normal, outcome);
            try std.testing.expectEqualDeep(input[2..4].*, output[0..2].*);
        } else try std.testing.expect(outcome == .failure);
    };
}

test "compositional origin guards compare the value after substitution" {
    const allocator = std.testing.allocator;
    const candidate: Property = .{ .region = 0, .kind = .reference_origin };
    const source: Property = .{ .region = 1, .kind = .reference_origin };
    const observation: Property = .{ .region = 2, .kind = .reference_origin };
    const ports = [_]Property{ candidate, source, observation };
    var block: InstructionList = .{};
    defer block.deinit(allocator);
    try block.emitFrom(allocator, observation, source, .copy);
    var transfer = try EffectSummary.publish(allocator, &block, &ports);
    defer transfer.deinit(allocator);
    for ([_]bool{ false, true }) |matches| {
        block.operations.clearRetainingCapacity();
        try block.emitOperands(allocator, observation, observation, candidate, .{ .require_identity = matches });
        var branch = try EffectSummary.publishBlock(allocator, &block, &ports, 0);
        defer branch.deinit(allocator);
        var composed = try transfer.then(allocator, &branch);
        defer composed.deinit(allocator);
        for ([_]bool{ false, true }) |same| {
            const inputs = [_]EffectSummary.Value{
                .{ .reference_origin = 7 },
                .{ .reference_origin = if (same) 7 else 8 },
                .{ .reference_origin = 9 },
            };
            var output: [3]EffectSummary.Value = undefined;
            const expected: EffectSummary.Outcome = if (same == matches) .normal else .disabled;
            try std.testing.expectEqual(expected, try composed.executeChecked(allocator, &.{ 0, 1, 2 }, &inputs, &output, 1));
            if (expected == .normal) try std.testing.expectEqualDeep(inputs[1], output[2]);
        }
    }
}

test "sparse compositional graph preserves checked disjointness through identity unification" {
    const allocator = std.testing.allocator;
    var facts: EffectSummary.AliasFacts = .{};
    defer facts.deinit(allocator);
    try facts.establish(allocator, 0, 3, .identity, false);
    try facts.establish(allocator, 1, 3, .overlap, false);
    try facts.establish(allocator, 2, 3, .identity, false);
    try std.testing.expectEqual(@as(?bool, null), facts.relation(0, 3, .overlap));
    try facts.establish(allocator, 0, 1, .identity, true);
    try std.testing.expectEqual(@as(?bool, false), facts.relation(0, 3, .overlap));
    try std.testing.expectEqual(@as(?bool, false), facts.relation(1, 3, .identity));
    try std.testing.expectEqual(@as(?bool, null), facts.relation(2, 3, .overlap));

    try facts.establish(allocator, 0, 3, .identity, false);
    try std.testing.expectEqual(@as(?bool, false), facts.relation(1, 3, .overlap));
}

test "compositional custody acquisition gives repeated calls independent identities" {
    const allocator = std.testing.allocator;
    const first: Property = .{ .region = 0, .kind = .value_custody };
    const second: Property = .{ .region = 1, .kind = .value_custody };
    const ports = [_]Property{ first, second };
    var instructions: InstructionList = .{};
    defer instructions.deinit(allocator);
    try instructions.emit(allocator, first, .acquire_custody);
    var callee = try EffectSummary.publish(allocator, &instructions, &.{first});
    defer callee.deinit(allocator);

    var started = try callee.composeBound(allocator, &ports, &.{0}, null, null);
    defer started.deinit(allocator);
    var twice = try callee.composeBound(allocator, &ports, &.{1}, &started, null);
    defer twice.deinit(allocator);
    const vacant: EffectSummary.Value = .{ .custody = null };
    var output: [2]EffectSummary.Value = undefined;
    try std.testing.expectEqual(.normal, try twice.executeChecked(allocator, &.{ 0, 1 }, &.{ vacant, vacant }, &output, 1));
    try std.testing.expect(output[0].custody != null);
    try std.testing.expect(output[1].custody != null);
    try std.testing.expect(output[0].custody != output[1].custody);
    const first_invocation = output;
    try std.testing.expectEqual(.normal, try twice.executeChecked(allocator, &.{ 0, 1 }, &.{ vacant, vacant }, &output, 2));
    try std.testing.expect(first_invocation[0].custody != output[0].custody);
    try std.testing.expect(first_invocation[1].custody != output[1].custody);
}

test "compositional projection replays a surviving write on later aliases" {
    const allocator = std.testing.allocator;
    const ports = [_]Property{
        .{ .region = 0, .kind = .occupancy },
        .{ .region = 1, .kind = .occupancy },
    };
    var block: InstructionList = .{};
    defer block.deinit(allocator);
    try block.emit(allocator, ports[1], .{ .set = false });
    var effect = try EffectSummary.publish(allocator, &block, &ports);
    defer effect.deinit(allocator);
    const alternatives: EffectSummary.Closure = .{ .effects = .fromOwnedSlice((&effect)[0..1]) };
    var observed = try std.DynamicBitSetUnmanaged.initEmpty(allocator, ports.len);
    defer observed.deinit(allocator);
    try alternatives.includeObservedPorts(allocator, &observed);
    try std.testing.expect(!observed.isSet(0) and observed.isSet(1));
    try std.testing.expectError(error.ObservableInput, alternatives.projectUnusedInputs(allocator, ports[0..1]));
    var projected = try alternatives.projectUnusedInputs(allocator, ports[1..]);
    defer projected.deinit(allocator);
    var rebound = try projected.effects.items[0].composeBound(allocator, &ports, &.{1}, null, null);
    defer rebound.deinit(allocator);
    for ([_]u32{ 0, 1 }) |target| {
        var output: [2]bool = undefined;
        try std.testing.expectEqual(null, rebound.apply(&.{ 0, target }, &.{ true, true }, &output));
        try std.testing.expectEqual([2]bool{ target != 0, false }, output);
    }
}

test "sparse compositional graph projects only unobserved ports" {
    const allocator = std.testing.allocator;
    const ports = [_]Property{
        .{ .region = 0, .kind = .local_control },
        .{ .region = 1, .kind = .local_control },
        .{ .region = 2, .kind = .local_control },
        .{ .region = 3, .kind = .local_control },
    };
    var block: InstructionList = .{};
    defer block.deinit(allocator);
    try block.emit(allocator, ports[2], .{ .require = true });
    try block.emit(allocator, ports[3], .{ .set = true });
    var effect = try EffectSummary.publish(allocator, &block, &ports);
    defer effect.deinit(allocator);
    const alternatives: EffectSummary.Closure = .{ .effects = .fromOwnedSlice((&effect)[0..1]) };
    var observed = try std.DynamicBitSetUnmanaged.initEmpty(allocator, ports.len);
    defer observed.deinit(allocator);
    observed.set(0);
    try alternatives.includeObservedPorts(allocator, &observed);
    try std.testing.expect(observed.isSet(0));
    try std.testing.expect(!observed.isSet(1));
    try std.testing.expect(observed.isSet(2));
    try std.testing.expect(observed.isSet(3));

    try std.testing.expectError(error.ObservableInput, alternatives.projectUnusedInputs(allocator, &.{ ports[0], ports[3] }));
    try std.testing.expectError(error.ObservableInput, alternatives.projectUnusedInputs(allocator, &.{ ports[0], ports[2] }));
    var projected = try alternatives.projectUnusedInputs(allocator, &.{ ports[0], ports[2], ports[3] });
    defer projected.deinit(allocator);
    var output: [3]bool = undefined;
    try std.testing.expectEqual(@as(?DiagnosticId, @enumFromInt(0)), projected.effects.items[0].apply(&.{ 0, 1, 2 }, &.{ false, false, false }, &output));
    try std.testing.expectEqual(null, projected.effects.items[0].apply(&.{ 0, 1, 2 }, &.{ false, true, false }, &output));
    try std.testing.expectEqual([3]bool{ false, true, true }, output);

    // The same write can be dropped when it belongs to a result, while
    // the check of an input is still required.
    var discarded_result = try effect.composeCall(allocator, ports[0..3], &.{ 0, 1, 2, EffectSummary.discarded_result }, null, null, 3, null);
    defer discarded_result.deinit(allocator);
    try std.testing.expectEqual(@as(?DiagnosticId, @enumFromInt(0)), discarded_result.apply(&.{ 0, 1, 2 }, &.{ false, false, false }, &output));
    try std.testing.expectEqual(null, discarded_result.apply(&.{ 0, 1, 2 }, &.{ false, false, true }, &output));
    try std.testing.expectEqual([3]bool{ false, false, true }, output);
}

test "sparse compositional graph keeps alias dependencies when projecting ports" {
    const allocator = std.testing.allocator;
    const left: Property = .{ .region = 0, .kind = .occupancy };
    const unused: Property = .{ .region = 1, .kind = .local_control };
    const right: Property = .{ .region = 2, .kind = .occupancy };
    const ports = [_]Property{ left, unused, right };
    const diagnostic: DiagnosticId = @enumFromInt(17);
    var stream: elementary.Instruction.Cursor = .{ .remaining = &.{.{
        .operation = .{ .require_separation = .{ .operands = .{ left, right }, .relation = .identity } },
        .diagnostic = diagnostic,
    }} };
    var effect = try EffectSummary.publishInstructions(allocator, &ports, &stream);
    defer effect.deinit(allocator);
    const alternatives: EffectSummary.Closure = .{ .effects = .fromOwnedSlice((&effect)[0..1]) };

    var observed = try std.DynamicBitSetUnmanaged.initEmpty(allocator, ports.len);
    defer observed.deinit(allocator);
    try alternatives.includeObservedPorts(allocator, &observed);
    try std.testing.expect(observed.isSet(0));
    try std.testing.expect(!observed.isSet(1));
    try std.testing.expect(observed.isSet(2));

    try std.testing.expectError(error.ObservableInput, alternatives.projectUnusedInputs(allocator, &.{left}));
    var projected = try alternatives.projectUnusedInputs(allocator, &.{ left, right });
    defer projected.deinit(allocator);
    var output: [2]bool = undefined;
    try std.testing.expectEqual(@as(?DiagnosticId, diagnostic), projected.effects.items[0].apply(&.{ 0, 0 }, &.{ true, true }, &output));
    try std.testing.expectEqual(null, projected.effects.items[0].apply(&.{ 0, 1 }, &.{ true, true }, &output));
}

test "compositional storage identities retain equality across call substitution" {
    const allocator = std.testing.allocator;
    const ports = [_]Property{
        .{ .region = 0, .kind = .reference_origin },
        .{ .region = 1, .kind = .reference_origin },
    };
    var builder = try EffectSummary.Builder.init(allocator, &ports, null);
    errdefer builder.effect.deinit(allocator);
    defer builder.deinitScratch(allocator);
    const left = try builder.intern(allocator, .{ .storage_identity = 0 });
    const right = try builder.intern(allocator, .{ .storage_identity = 1 });
    const diagnostic: DiagnosticId = @enumFromInt(0);
    try std.testing.expect(try builder.recordCheck(allocator, .{
        .operand = left,
        .other = right,
        .expected = true,
        .origin = diagnostic,
    }));
    try builder.appendOutput(allocator, left);
    try builder.appendOutput(allocator, right);
    var effect = try builder.seal(allocator);
    defer effect.deinit(allocator);

    var output: [2]EffectSummary.Value = undefined;
    const input = [_]EffectSummary.Value{ .absent_observation, .absent_observation };
    try std.testing.expectEqualDeep(EffectSummary.Outcome{ .failure = diagnostic }, try effect.executeChecked(allocator, &.{ 0, 1 }, &input, &output, 1));

    var aliased = try effect.composeBound(allocator, ports[0..1], &.{ 0, 0 }, null, null);
    defer aliased.deinit(allocator);
    try std.testing.expectEqual(.normal, try aliased.executeChecked(allocator, &.{7}, input[0..1], output[0..1], 1));
    try std.testing.expectEqualDeep(EffectSummary.Value{ .reference_origin = 7 }, output[0]);
}

test "compositional lexical storage stays private while its violations survive projection" {
    const allocator = std.testing.allocator;
    const external: Property = .{ .region = 0, .kind = .occupancy };
    const local: Property = .{ .region = Property.lexicalRegion(0), .kind = .occupancy };
    const interface = [_]Property{ external, local };

    var initialize: InstructionList = .{};
    defer initialize.deinit(allocator);
    try initialize.emit(allocator, local, .{ .set = false });
    var prefix = try EffectSummary.publish(allocator, &initialize, &interface);
    defer prefix.deinit(allocator);
    try std.testing.expectEqual(@as(?u32, 0), prefix.exitEntryCoordinate(0));

    const diagnostic: DiagnosticId = @enumFromInt(0);
    var requirements: elementary.Instruction.Cursor = .{ .remaining = &.{.{
        .operation = .{ .property = .{ .target = external, .action = .{ .require = true } } },
        .diagnostic = diagnostic,
    }} };
    var callee = try EffectSummary.publishInstructions(allocator, &.{external}, &requirements);
    defer callee.deinit(allocator);
    var bound = try callee.composeBound(allocator, &interface, &.{1}, &prefix, null);
    defer bound.deinit(allocator);
    const edges = [_]EffectSummary.FlowEdge{.{ .effect = &bound, .target = 1 }};
    var closure = try EffectSummary.closeFlow(allocator, &interface, &.{ &edges, &.{} }, 0, 1);
    defer closure.deinit(allocator);
    var projected = try closure.projectLocals(allocator, &.{external}, 1);
    defer projected.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), projected.effects.items.len);
    const effect = &projected.effects.items[0];
    try std.testing.expectEqualDeep(&[_]Property{external}, effect.ports);
    var output: [1]bool = undefined;
    try std.testing.expectEqualDeep(EffectSummary.Outcome{ .failure = diagnostic }, effect.execute(&.{0}, &[_]bool{true}, &output, 1));
}

test "compositional acquisition receipts remain distinct from storage generations" {
    const allocator = std.testing.allocator;
    const receipt: Property = .{ .region = 0, .kind = .acquisition_receipt };
    const copied: Property = .{ .region = 1, .kind = .acquisition_receipt };
    const generation: Property = .{ .region = 0, .kind = .generation };
    const ports = [_]Property{ receipt, copied, generation };

    var acquire: elementary.Instruction.Cursor = .{ .remaining = &.{.{
        .operation = .{ .property = .{ .target = receipt, .action = .fresh } },
        .diagnostic = @enumFromInt(18),
    }} };
    var issued = try EffectSummary.publishInstructions(allocator, &ports, &acquire);
    defer issued.deinit(allocator);
    try std.testing.expectError(error.ObservableInput, issued.composeCall(allocator, ports[1..], &.{ EffectSummary.discarded_result, 0, 1 }, null, null, 0, null));
    var copy: elementary.Instruction.Cursor = .{ .remaining = &.{.{
        .operation = .{ .property = .{ .target = copied, .source = receipt, .action = .move_linear } },
        .diagnostic = @enumFromInt(17),
    }} };
    var duplicate: elementary.Instruction.Cursor = .{ .remaining = &.{.{
        .operation = .{ .property = .{ .target = copied, .source = receipt, .action = .copy } },
    }} };
    try std.testing.expectError(error.InvalidProperty, EffectSummary.publishInstructions(allocator, &ports, &duplicate));
    var forwarded = try EffectSummary.publishInstructions(allocator, &ports, &copy);
    defer forwarded.deinit(allocator);
    var composed = try issued.then(allocator, &forwarded);
    defer composed.deinit(allocator);

    // An input forwarded intact is not a new acquisition. The same
    // move after authenticated issuance returns that one receipt.
    try std.testing.expect(!try forwarded.exitProvesAcquisition(allocator, 1, null, true));
    try std.testing.expect(try composed.exitProvesAcquisition(allocator, 1, null, true));
    try std.testing.expect(try composed.exitProvesAcquisition(allocator, 0, null, false));
    try std.testing.expect(!try composed.exitProvesAcquisition(allocator, 0, null, true));

    const prior: EffectSummary.Value = .{ .generation = .{ .invocation = 0, .name = 1 } };
    const prior_receipt: EffectSummary.Value = .{ .acquisition_receipt = .{ .invocation = 0, .name = 1 } };
    var output: [ports.len]EffectSummary.Value = undefined;
    try std.testing.expectEqual(.normal, try composed.executeChecked(allocator, &.{ 0, 1, 0 }, &.{ .absent_receipt, .absent_receipt, prior }, &output, 1));
    try std.testing.expectEqualDeep(EffectSummary.Value.absent_receipt, output[0]);
    try std.testing.expect(output[1] == .acquisition_receipt);
    try std.testing.expect(!std.meta.eql(prior_receipt, output[1]));
    try std.testing.expectEqualDeep(prior, output[2]);
    const occupied: EffectSummary.Value = .{ .acquisition_receipt = .{ .invocation = 0, .name = 2 } };
    try std.testing.expectEqualDeep(EffectSummary.Outcome{ .failure = @enumFromInt(17) }, try composed.executeChecked(allocator, &.{ 0, 1, 0 }, &.{ .absent_receipt, occupied, prior }, &output, 1));
    try std.testing.expectEqualDeep(EffectSummary.Outcome{ .failure = @enumFromInt(18) }, try composed.executeChecked(allocator, &.{ 0, 1, 0 }, &.{ prior_receipt, .absent_receipt, prior }, &output, 1));
    try std.testing.expectError(error.InvalidInterface, composed.executeChecked(allocator, &.{ 0, 1, 0 }, &.{ prior, prior_receipt, prior }, &output, 1));

    var counterfeit: elementary.Instruction.Cursor = .{ .remaining = &.{.{
        .operation = .{ .property = .{ .target = generation, .source = receipt, .action = .copy } },
    }} };
    try std.testing.expectError(error.InvalidProperty, EffectSummary.publishInstructions(allocator, &ports, &counterfeit));
    try std.testing.expectError(error.InvalidInterface, issued.rebind(allocator, &ports, &.{ 2, 1, 0 }));
    const caller_ports = [_]Property{ .{ .region = 2, .kind = .acquisition_receipt }, copied, generation };
    try std.testing.expectEqual(.normal, try issued.executeChecked(allocator, &.{ 2, 1, 0 }, &.{ .absent_receipt, .absent_receipt, prior }, &output, 1));
    var bound = try issued.rebind(allocator, &caller_ports, &.{ 0, 1, 2 });
    defer bound.deinit(allocator);
    try std.testing.expectEqual(.normal, try bound.executeChecked(allocator, &.{ 2, 1, 0 }, &.{ .absent_receipt, .absent_receipt, prior }, &output, 1));
    try std.testing.expect(output[0] == .acquisition_receipt);
    try std.testing.expectEqualDeep(prior, output[2]);

    var clear: elementary.Instruction.Cursor = .{ .remaining = &.{.{
        .operation = .{ .property = .{ .target = receipt, .action = .clear_receipt } },
    }} };
    var unavailable = try EffectSummary.publishInstructions(allocator, &ports, &clear);
    defer unavailable.deinit(allocator);
    var forwarded_absence = try unavailable.then(allocator, &forwarded);
    defer forwarded_absence.deinit(allocator);
    try std.testing.expectEqual(.normal, try forwarded_absence.executeChecked(allocator, &.{ 0, 1, 0 }, &.{ prior_receipt, .absent_receipt, prior }, &output, 1));
    try std.testing.expectEqualDeep([_]EffectSummary.Value{ .absent_receipt, .absent_receipt, prior }, output);
}

test "compositional acquisition closure preserves consecutive resource identities" {
    const allocator = std.testing.allocator;
    const current: Property = .{ .region = 0, .kind = .acquisition_receipt };
    const previous: Property = .{ .region = 1, .kind = .acquisition_receipt };
    const ports = [_]Property{ current, previous };
    var block: InstructionList = .{};
    defer block.deinit(allocator);
    try block.emit(allocator, previous, .clear_receipt);
    try block.emitFrom(allocator, previous, current, .move_linear);
    try block.emit(allocator, current, .fresh);
    var acquire = try EffectSummary.publish(allocator, &block, &ports);
    defer acquire.deinit(allocator);
    var identity = try EffectSummary.publishIdentity(allocator, &ports);
    defer identity.deinit(allocator);

    var closed = try EffectSummary.closeLoop(allocator, &ports, &.{&acquire}, &.{&identity});
    defer closed.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 3), closed.effects.items.len);
    const candidates = [_]*const EffectSummary{ &closed.effects.items[0], &closed.effects.items[1], &closed.effects.items[2] };
    try std.testing.expect(try EffectSummary.coversIterations(allocator, &.{&acquire}, &candidates));

    const entry: EffectSummary.Value = .{ .acquisition_receipt = .{ .invocation = 0, .name = 0 } };
    var observed: [3]bool = @splat(false);
    for (closed.effects.items) |*effect| {
        var output: [2]EffectSummary.Value = undefined;
        try std.testing.expectEqual(.normal, try effect.executeChecked(allocator, &.{ 0, 1 }, &.{ entry, .absent_receipt }, &output, 1));
        const retained: usize = if (std.meta.eql(output[0], entry)) 0 else if (std.meta.eql(output[1], entry)) 1 else 2;
        if (retained != 0) try std.testing.expect(!std.meta.eql(output[0], output[1]));
        observed[retained] = true;
    }
    try std.testing.expectEqual([_]bool{ true, true, true }, observed);
}

test "compositional receipt consumption requires availability on each use" {
    const allocator = std.testing.allocator;
    const receipt: Property = .{ .region = 0, .kind = .acquisition_receipt };
    var block: InstructionList = .{};
    defer block.deinit(allocator);
    try block.emit(allocator, receipt, .consume_receipt);
    block.operations.items[0].diagnostic = @enumFromInt(17);
    var consume = try EffectSummary.publish(allocator, &block, &.{receipt});
    defer consume.deinit(allocator);
    var twice = try consume.then(allocator, &consume);
    defer twice.deinit(allocator);

    const available: EffectSummary.Value = .{ .acquisition_receipt = .{ .invocation = 0, .name = 1 } };
    var output: [1]EffectSummary.Value = undefined;
    try std.testing.expectEqualDeep(.normal, try consume.executeChecked(allocator, &.{0}, &.{available}, &output, 1));
    try std.testing.expectEqualDeep(EffectSummary.Value.absent_receipt, output[0]);
    const missing: EffectSummary.Outcome = .{ .failure = @enumFromInt(17) };
    try std.testing.expectEqualDeep(missing, try consume.executeChecked(allocator, &.{0}, &.{.absent_receipt}, &output, 1));
    try std.testing.expectEqualDeep(missing, try twice.executeChecked(allocator, &.{0}, &.{available}, &output, 1));

    const second: Property = .{ .region = 1, .kind = .acquisition_receipt };
    try block.emit(allocator, second, .consume_receipt);
    var consume_both = try EffectSummary.publish(allocator, &block, &.{ receipt, second });
    defer consume_both.deinit(allocator);
    try std.testing.expectError(error.ConflictingReceiptBindings, consume_both.rebind(allocator, &.{receipt}, &.{ 0, 0 }));
    var two_outputs: [2]EffectSummary.Value = undefined;
    try std.testing.expectError(error.ConflictingReceiptBindings, consume_both.executeChecked(allocator, &.{ 0, 1 }, &.{ available, available }, &two_outputs, 1));
    const distinct: EffectSummary.Value = .{ .acquisition_receipt = .{ .invocation = 0, .name = 2 } };
    try std.testing.expectEqual(.normal, try consume_both.executeChecked(allocator, &.{ 0, 1 }, &.{ available, distinct }, &two_outputs, 1));
}

test "compositional acquisition issues a receipt only on success" {
    const allocator = std.testing.allocator;
    const success: Property = .{ .region = 0, .kind = .control };
    const receipt: Property = .{ .region = 0, .kind = .acquisition_receipt };
    const ports = [_]Property{ success, receipt };
    var block: InstructionList = .{};
    defer block.deinit(allocator);
    try block.emitFrom(allocator, receipt, success, .issue_receipt_if);
    var issue = try EffectSummary.publish(allocator, &block, &ports);
    defer issue.deinit(allocator);

    block.operations.clearRetainingCapacity();
    try block.emit(allocator, receipt, .consume_receipt);
    var consume = try EffectSummary.publish(allocator, &block, &ports);
    defer consume.deinit(allocator);
    var composed = try issue.then(allocator, &consume);
    defer composed.deinit(allocator);

    try std.testing.expect(!try issue.exitProvesAcquisition(allocator, 1, null, true));
    try std.testing.expect(!try composed.exitProvesAcquisition(allocator, 1, null, true));
    for ([_]bool{ false, true }) |ok| {
        var selected = try issue.rebind(allocator, &.{receipt}, &.{ EffectSummary.literalControlBinding(ok), 0 });
        defer selected.deinit(allocator);
        try std.testing.expect(try selected.exitProvesAcquisition(allocator, 0, null, ok));
        try std.testing.expect(!try selected.exitProvesAcquisition(allocator, 0, null, !ok));
        var bound = try composed.rebind(allocator, &.{receipt}, &.{ EffectSummary.literalControlBinding(ok), 0 });
        defer bound.deinit(allocator);
        var output: [1]EffectSummary.Value = undefined;
        const expected: EffectSummary.Outcome = if (ok) .normal else .{ .failure = @enumFromInt(0) };
        try std.testing.expectEqualDeep(expected, try bound.executeChecked(allocator, &.{0}, &.{.absent_receipt}, &output, 1));
        if (ok) try std.testing.expectEqualDeep(EffectSummary.Value.absent_receipt, output[0]);
    }

    block.operations.clearRetainingCapacity();
    try block.emit(allocator, success, .{ .require = true });
    var guard = try EffectSummary.publishBlock(allocator, &block, &ports, 0);
    defer guard.deinit(allocator);
    var guarded_issue = try guard.then(allocator, &issue);
    defer guarded_issue.deinit(allocator);
    var guarded_consume = try guarded_issue.then(allocator, &consume);
    defer guarded_consume.deinit(allocator);

    // Keep the symbolic guard and the vacancy check. The consume adds no obligation.
    try std.testing.expectEqual(guarded_issue.checks.items.len, guarded_consume.checks.items.len);
    var output: [2]EffectSummary.Value = undefined;
    try std.testing.expectEqualDeep(EffectSummary.Outcome.normal, try guarded_consume.executeChecked(
        allocator,
        &.{ 0, 1 },
        &.{ .{ .boolean = true }, .absent_receipt },
        &output,
        1,
    ));
    try std.testing.expectEqualDeep(EffectSummary.Value.absent_receipt, output[1]);
    try std.testing.expectEqualDeep(EffectSummary.Outcome.disabled, try guarded_consume.executeChecked(
        allocator,
        &.{ 0, 1 },
        &.{ .{ .boolean = false }, .absent_receipt },
        &output,
        1,
    ));
}

test "compositional receipt branches follow the transferred value" {
    const allocator = std.testing.allocator;
    const outcome: Property = .{ .region = 0, .kind = .control };
    const source: Property = .{ .region = 0, .kind = .acquisition_receipt };
    const destination: Property = .{ .region = 1, .kind = .acquisition_receipt };
    const ports = [_]Property{ outcome, source, destination };
    var block: InstructionList = .{};
    defer block.deinit(allocator);
    try block.emitFrom(allocator, source, outcome, .issue_receipt_if);
    try block.emitFrom(allocator, destination, source, .move_linear);
    var producer = try EffectSummary.publish(allocator, &block, &ports);
    defer producer.deinit(allocator);

    for ([_]bool{ false, true }) |available| {
        block.operations.clearRetainingCapacity();
        try block.emit(allocator, destination, .{ .require_available = available });
        if (available) try block.emit(allocator, destination, .consume_receipt);
        var consumer = try EffectSummary.publishBlock(allocator, &block, &ports, 0);
        defer consumer.deinit(allocator);
        var combined = try producer.then(allocator, &consumer);
        defer combined.deinit(allocator);

        for ([_]bool{ false, true }) |success| {
            const inputs = [_]EffectSummary.Value{ .{ .boolean = success }, .absent_receipt, .absent_receipt };
            var output: [3]EffectSummary.Value = undefined;
            const expected: EffectSummary.Outcome = if (success == available) .normal else .disabled;
            try std.testing.expectEqual(expected, try combined.executeChecked(allocator, &.{ 0, 1, 2 }, &inputs, &output, 1));
            if (expected == .normal) {
                try std.testing.expectEqualDeep(EffectSummary.Value.absent_receipt, output[1]);
                try std.testing.expectEqualDeep(EffectSummary.Value.absent_receipt, output[2]);
            }
        }
    }
}

test "compositional terminal effects retain only guards that reach diagnostics" {
    const allocator = std.testing.allocator;
    const value: Property = .{ .region = 0, .kind = .occupancy };
    const flag: Property = .{ .region = 1, .kind = .control };
    const ports = [_]Property{ value, flag };
    var block: InstructionList = .{};
    defer block.deinit(allocator);
    try block.emit(allocator, value, .{ .require = true });
    var check = try EffectSummary.publish(allocator, &block, &ports);
    defer check.deinit(allocator);
    block.operations.clearRetainingCapacity();
    try block.emit(allocator, flag, .{ .require = true });
    var guard = try EffectSummary.publishBlock(allocator, &block, &ports, 0);
    defer guard.deinit(allocator);
    var stop = try EffectSummary.disabledEffect(allocator, &ports);
    defer stop.deinit(allocator);
    var baseline = try check.then(allocator, &stop);
    defer baseline.deinit(allocator);
    var trailing = try check.then(allocator, &guard);
    defer trailing.deinit(allocator);
    var terminal = try trailing.then(allocator, &stop);
    defer terminal.deinit(allocator);
    try std.testing.expect(try baseline.sameEffect(allocator, &terminal));
    try std.testing.expectEqual(baseline.nodes.items.len, terminal.nodes.items.len);

    var guarded = try guard.then(allocator, &check);
    defer guarded.deinit(allocator);
    var guarded_terminal = try guarded.then(allocator, &stop);
    defer guarded_terminal.deinit(allocator);
    var widened = try std.DynamicBitSetUnmanaged.initEmpty(allocator, ports.len);
    defer widened.deinit(allocator);
    widened.set(0);
    try std.testing.expect(!try guarded_terminal.exportsAnyInput(allocator, &widened));
    widened.set(1);
    try std.testing.expect(try guarded_terminal.exportsAnyInput(allocator, &widened));
    var output: [2]bool = undefined;
    try std.testing.expectEqual(.disabled, guarded_terminal.execute(&.{ 0, 1 }, &[_]bool{ false, false }, &output, 0));
    try std.testing.expectEqualDeep(EffectSummary.Outcome{ .failure = @enumFromInt(0) }, guarded_terminal.execute(&.{ 0, 1 }, &[_]bool{ false, true }, &output, 0));
}

test "compositional acquisitions re-evaluate their result after consumption" {
    const allocator = std.testing.allocator;
    const outcome: Property = .{ .region = 0, .kind = .local_control };
    const receipt: Property = .{ .region = 0, .kind = .acquisition_receipt };
    const ports = [_]Property{ outcome, receipt };
    var identity = try EffectSummary.publishIdentity(allocator, &ports);
    defer identity.deinit(allocator);
    var acquisitions = try identity.acquireOnInterface(allocator, outcome, receipt, @enumFromInt(0));
    defer for (&acquisitions) |*effect| effect.deinit(allocator);
    var block: InstructionList = .{};
    defer block.deinit(allocator);
    try block.emit(allocator, receipt, .consume_receipt);
    var consume = try EffectSummary.publish(allocator, &block, &ports);
    defer consume.deinit(allocator);
    var completed = try acquisitions[1].then(allocator, &consume);
    defer completed.deinit(allocator);
    const input = [_]EffectSummary.Value{ .{ .boolean = false }, .absent_receipt };
    var output: [2]EffectSummary.Value = undefined;
    try std.testing.expectEqual(.normal, try completed.executeChecked(allocator, &.{ 0, 1 }, &input, &output, 1));
    try std.testing.expect(output[0].boolean);
    try std.testing.expectEqualDeep(EffectSummary.Value.absent_receipt, output[1]);

    var failed_retry = try completed.then(allocator, &acquisitions[0]);
    defer failed_retry.deinit(allocator);
    try std.testing.expectEqual(.normal, try failed_retry.executeChecked(allocator, &.{ 0, 1 }, &input, &output, 1));
    try std.testing.expect(!output[0].boolean);
    try std.testing.expectEqualDeep(EffectSummary.Value.absent_receipt, output[1]);

    const arms = [_]*const EffectSummary{ &acquisitions[0], &completed };
    var closure = try EffectSummary.closeLoop(allocator, &ports, &arms, &.{&identity});
    defer closure.deinit(allocator);
    var candidates: std.ArrayList(*const EffectSummary) = .empty;
    defer candidates.deinit(allocator);
    for (closure.effects.items) |*effect| try candidates.append(allocator, effect);
    try std.testing.expect(try EffectSummary.coversIterations(allocator, &arms, candidates.items));

    const occupied = [_]EffectSummary.Value{ .{ .boolean = false }, .{ .acquisition_receipt = .{ .invocation = 0, .name = 0 } } };
    for (&acquisitions) |*effect| {
        try std.testing.expectEqualDeep(EffectSummary.Outcome{ .failure = @enumFromInt(0) }, try effect.executeChecked(allocator, &.{ 0, 1 }, &occupied, &output, 1));
    }
}

test "compositional storage selection uses current versions and preserves the frame" {
    const allocator = std.testing.allocator;
    const origin: Property = .{ .region = 0, .kind = .reference_origin };
    const observed: Property = .{ .region = 0, .kind = .generation_snapshot };
    const flag: Property = .{ .region = 0, .kind = .control };
    const left: Property = .{ .region = 1, .kind = .reference_origin };
    const right: Property = .{ .region = 2, .kind = .reference_origin };
    const left_generation: Property = .{ .region = 1, .kind = .generation };
    const right_generation: Property = .{ .region = 2, .kind = .generation };
    const saved: Property = .{ .region = 4, .kind = .generation_snapshot };
    const ports = [_]Property{
        origin,                                   observed,                                 flag,                                 left,                                 right,                                     left_generation,                           right_generation,
        .{ .region = 1, .kind = .backing_valid }, .{ .region = 2, .kind = .backing_valid }, .{ .region = 1, .kind = .authority }, .{ .region = 2, .kind = .authority }, .{ .region = 1, .kind = .read_authority }, .{ .region = 2, .kind = .read_authority }, .{ .region = 1, .kind = .occupancy },
        .{ .region = 2, .kind = .occupancy },     saved,                                    .{ .region = 1, .kind = .custody },   .{ .region = 2, .kind = .custody },
    };
    var arms: [2]EffectSummary = undefined;
    var count: usize = 0;
    defer for (arms[0..count]) |*effect| effect.deinit(allocator);
    for ([_]bool{ false, true }, &arms) |takes_left, *effect| {
        var block: InstructionList = .{};
        defer block.deinit(allocator);
        try block.emit(allocator, flag, .{ .require = takes_left });
        try block.emitFrom(allocator, origin, if (takes_left) left else right, .copy);
        try block.emitFrom(allocator, observed, if (takes_left) left_generation else right_generation, .copy);
        effect.* = try EffectSummary.publishBlock(allocator, &block, &ports, 0);
        count += 1;
    }
    const branches = [_]EffectSummary.FlowEdge{
        .{ .target = 1, .effect = &arms[0] },
        .{ .target = 1, .effect = &arms[1] },
    };
    var selection = try EffectSummary.closeFlow(allocator, &ports, &.{ &branches, &.{} }, 0, 1);
    defer selection.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), selection.effects.items.len);
    const chosen = &selection.effects.items[0];
    const validation: elementary.Instruction.ObservationAccess.Validation = .{
        .backing = @enumFromInt(17),
        .temporal = @enumFromInt(18),
    };
    const write: elementary.Instruction = .{ .operation = .{ .access_observation = .{
        .source = .stored(origin.region),
        .use = .{ .write = .{ .validation = validation, .operands = &.{}, .authority = @enumFromInt(19), .mode = .whole } },
    } } };
    const read: elementary.Instruction = .{ .operation = .{ .access_observation = .{
        .source = .stored(origin.region),
        .use = .{ .read = .{ .validation = validation, .authority = @enumFromInt(19), .occupancy = @enumFromInt(20) } },
    } } };
    const vacancy: DiagnosticId = @enumFromInt(22);
    var initialize = write;
    initialize.operation.access_observation.use.write.mode = .{ .initialize = vacancy };
    var published = try chosen.thenInstructions(allocator, &.{initialize});
    defer published.deinit(allocator);
    var duplicate = try published.thenInstructions(allocator, &.{initialize});
    defer duplicate.deinit(allocator);
    var borrow = read;
    borrow.operation.access_observation.use.read.write_authority = @enumFromInt(21);
    var borrowed = try chosen.thenInstructions(allocator, &.{borrow});
    defer borrowed.deinit(allocator);
    var written = try chosen.thenInstructions(allocator, &.{
        write,
        read,
        .{ .operation = .{ .property = .{ .target = saved, .source = observed, .action = .copy } } },
    });
    defer written.deinit(allocator);
    const formal_generation: Property = .{ .region = 0, .kind = .generation };
    const formal_snapshot: Property = .{ .region = 0, .kind = .generation_snapshot };
    var renewal: InstructionList = .{};
    defer renewal.deinit(allocator);
    try renewal.emit(allocator, formal_generation, .fresh);
    var invalidate = try EffectSummary.publish(allocator, &renewal, &.{ formal_generation, formal_snapshot });
    defer invalidate.deinit(allocator);
    try renewal.emitFrom(allocator, formal_snapshot, formal_generation, .copy);
    var renew = try EffectSummary.publish(allocator, &renewal, &.{ formal_generation, formal_snapshot });
    defer renew.deinit(allocator);
    const call: EffectSummary.CallTransition = .{
        .coordinates = &.{ EffectSummary.discarded_result, 1 },
        .origins = &.{ .{ .origin = origin }, null },
        .input_count = 2,
        .continuation = &.{read},
    };
    var invalidated_by_call = try call.apply(allocator, &written, &invalidate);
    defer invalidated_by_call.deinit(allocator);
    var renewed_by_call = try call.apply(allocator, &written, &renew);
    defer renewed_by_call.deinit(allocator);

    const retirement_properties = [_]Property.Kind{ .custody, .occupancy, .backing_valid, .authority, .read_authority, .generation };
    var retirement_ports: [retirement_properties.len]Property = undefined;
    for (retirement_properties, &retirement_ports) |kind, *property|
        property.* = .{ .region = 0, .kind = kind };
    const retire_diagnostic: DiagnosticId = @enumFromInt(21);
    var retire_stream: elementary.Instruction.Cursor = .{ .remaining = &.{.{
        .operation = .{ .retire_storage = 0 },
        .diagnostic = retire_diagnostic,
    }} };
    var retirement = try EffectSummary.publishInstructions(allocator, &retirement_ports, &retire_stream);
    defer retirement.deinit(allocator);
    const retire_call: EffectSummary.CallTransition = .{
        .coordinates = &.{ 0, 0, 0, 0, 0, 0 },
        .origins = &.{ .{ .origin = origin }, .{ .origin = origin }, .{ .origin = origin }, .{ .origin = origin }, .{ .origin = origin }, .{ .origin = origin } },
        .input_count = retirement_ports.len,
    };
    var retired = try retire_call.apply(allocator, chosen, &retirement);
    defer retired.deinit(allocator);
    var retired_access = try retired.thenInstructions(allocator, &.{read});
    defer retired_access.deinit(allocator);
    const empty_right: elementary.Instruction = .{ .operation = .{ .property = .{ .target = ports[14], .action = .{ .set = false } } } };
    var mixed = try chosen.thenInstructions(allocator, &.{ write, empty_right, read });
    defer mixed.deinit(allocator);
    var separated = try written.thenInstructions(allocator, &.{ empty_right, read });
    defer separated.deinit(allocator);
    var stale = try written.thenInstructions(allocator, &.{
        .{ .operation = .{ .property = .{ .target = right_generation, .action = .fresh } } },
        read,
    });
    defer stale.deinit(allocator);
    var identity = try EffectSummary.publishIdentity(allocator, &ports);
    defer identity.deinit(allocator);
    var unknown = try identity.thenInstructions(allocator, &.{read});
    defer unknown.deinit(allocator);

    const iteration = [_]elementary.Instruction{
        read,
        .{ .operation = .{ .property = .{ .target = right_generation, .action = .fresh } } },
    };
    const enter = [_]EffectSummary.FlowEdge{.{ .effect = &written, .target = 1 }};
    const loop = [_]EffectSummary.FlowEdge{
        .{ .target = 1, .accesses = &iteration },
        .{ .effect = &identity, .target = 2 },
    };
    var closed = try EffectSummary.closeFlow(allocator, &ports, &.{ &enter, &loop, &.{} }, 0, 2);
    defer closed.deinit(allocator);
    var diverging = try EffectSummary.closeFlow(allocator, &ports, &.{ &enter, loop[0..1], &.{} }, 0, 2);
    defer diverging.deinit(allocator);

    const generation: EffectSummary.Value = .{ .generation = .{ .invocation = 0, .name = 0 } };
    const mapping = [_]u32{ 0, 0, 0, 1, 2, 1, 2, 1, 2, 1, 2, 1, 2, 1, 2, 4, 1, 2 };
    for ([_]bool{ false, true }) |takes_left| {
        var input = [_]EffectSummary.Value{
            .absent_observation,        generation,                 .{ .boolean = takes_left },
            .{ .reference_origin = 1 }, .{ .reference_origin = 2 }, generation,
            generation,                 .{ .boolean = true },       .{ .boolean = true },
            .{ .boolean = true },       .{ .boolean = true },       .{ .boolean = true },
            .{ .boolean = true },       .{ .boolean = false },      .{ .boolean = false },
            .absent_observation,        .{ .custody = 42 },         .{ .custody = 43 },
        };
        var output: [ports.len]EffectSummary.Value = undefined;
        // A selected write and a later direct one use the same frontier.
        // Discover aliasing only after publication. Both schedules must
        // reject the read exactly when the selected place was emptied.
        for ([_]bool{ false, true }) |alias| {
            var actual = mapping;
            var state = input;
            if (alias) {
                for (&actual) |*region| if (region.* == 2) {
                    region.* = 1;
                };
                state[4] = state[3];
                state[17] = state[16];
            }
            const result: EffectSummary.Outcome = if (alias or !takes_left) .{ .failure = @enumFromInt(20) } else .normal;
            for ([_]*const EffectSummary{ &mixed, &separated }) |summary| {
                try std.testing.expectEqualDeep(result, try summary.executeChecked(allocator, &actual, &state, &output, 1));
                if (result == .normal) try std.testing.expect(output[13].boolean and !output[14].boolean);
            }
        }
        try std.testing.expectEqual(.normal, try retired.executeChecked(allocator, &mapping, &input, &output, 1));
        const retired_custody: usize = if (takes_left) 16 else 17;
        const remaining_custody: usize = if (takes_left) 17 else 16;
        try std.testing.expectEqualDeep(EffectSummary.Value{ .custody = null }, output[retired_custody]);
        try std.testing.expectEqualDeep(input[remaining_custody], output[remaining_custody]);
        try std.testing.expect(output[7].boolean != takes_left);
        try std.testing.expect(output[8].boolean == takes_left);
        try std.testing.expectEqualDeep(EffectSummary.Outcome{ .failure = validation.backing }, try retired_access.executeChecked(allocator, &mapping, &input, &output, 1));
        const selected_occupancy: usize = if (takes_left) 13 else 14;
        try std.testing.expectEqual(.normal, try published.executeChecked(allocator, &mapping, &input, &output, 1));
        try std.testing.expectEqual(takes_left, output[13].boolean);
        try std.testing.expectEqual(!takes_left, output[14].boolean);
        try std.testing.expectEqualDeep(EffectSummary.Outcome{ .failure = vacancy }, try duplicate.executeChecked(allocator, &mapping, &input, &output, 1));
        try std.testing.expectEqualDeep(EffectSummary.Outcome{ .failure = @enumFromInt(20) }, try borrowed.executeChecked(allocator, &mapping, &input, &output, 1));
        const permission: usize = if (takes_left) 9 else 10;
        input[permission].boolean = false;
        try std.testing.expectEqualDeep(EffectSummary.Outcome{ .failure = @enumFromInt(21) }, try borrowed.executeChecked(allocator, &mapping, &input, &output, 1));
        input[permission].boolean = true;
        input[selected_occupancy].boolean = true;
        try std.testing.expectEqual(.normal, try borrowed.executeChecked(allocator, &mapping, &input, &output, 1));
        try std.testing.expectEqualSlices(EffectSummary.Value, input[2..], output[2..]);
        try std.testing.expectEqualDeep(EffectSummary.Outcome{ .failure = retire_diagnostic }, try retired.executeChecked(allocator, &mapping, &input, &output, 1));
        input[selected_occupancy] = .{ .boolean = false };
        const custody = input[retired_custody];
        input[retired_custody] = .{ .custody = null };
        try std.testing.expectEqualDeep(EffectSummary.Outcome{ .failure = retire_diagnostic }, try retired.executeChecked(allocator, &mapping, &input, &output, 1));
        input[retired_custody] = custody;

        try std.testing.expectEqual(.normal, try written.executeChecked(allocator, &mapping, &input, &output, 1));
        try std.testing.expectEqual(takes_left, output[13].boolean);
        try std.testing.expectEqual(!takes_left, output[14].boolean);
        try std.testing.expectEqualDeep(EffectSummary.Outcome{ .failure = validation.temporal }, try invalidated_by_call.executeChecked(allocator, &mapping, &input, &output, 1));
        try std.testing.expectEqual(.normal, try renewed_by_call.executeChecked(allocator, &mapping, &input, &output, 1));
        const changed_generation: usize = if (takes_left) 5 else 6;
        const unchanged_generation: usize = if (takes_left) 6 else 5;
        try std.testing.expectEqualDeep(output[changed_generation], output[1]);
        try std.testing.expect(!std.meta.eql(generation, output[changed_generation]));
        try std.testing.expectEqualDeep(generation, output[unchanged_generation]);
        try std.testing.expectEqualDeep(generation, output[15]);
        const expected: EffectSummary.Outcome = if (takes_left) .normal else .{ .failure = validation.temporal };
        var reached_temporal_failure = false;
        for (closed.effects.items) |*effect| {
            const outcome = try effect.executeChecked(allocator, &mapping, &input, &output, 1);
            if (outcome == .failure) {
                try std.testing.expectEqual(validation.temporal, outcome.failure);
                reached_temporal_failure = true;
            }
        }
        try std.testing.expectEqual(!takes_left, reached_temporal_failure);
        reached_temporal_failure = false;
        for (diverging.effects.items) |*effect| {
            const outcome = try effect.executeChecked(allocator, &mapping, &input, &output, 1);
            try std.testing.expect(outcome != .normal);
            if (outcome == .failure) {
                try std.testing.expectEqual(validation.temporal, outcome.failure);
                reached_temporal_failure = true;
            }
        }
        try std.testing.expectEqual(!takes_left, reached_temporal_failure);

        try std.testing.expectEqualDeep(expected, try stale.executeChecked(allocator, &mapping, &input, &output, 1));
        try std.testing.expectEqualDeep(EffectSummary.Outcome{ .failure = validation.backing }, try unknown.executeChecked(allocator, &mapping, &input, &output, 1));
    }
}

test "compositional boundary projection preserves linear receipts" {
    const allocator = std.testing.allocator;
    const receipt: Property = .{ .region = 0, .kind = .acquisition_receipt };
    const ports = [_]Property{receipt};
    var block: InstructionList = .{};
    defer block.deinit(allocator);
    try block.emit(allocator, receipt, .clear_receipt);
    try block.emit(allocator, receipt, .fresh);
    var effects: EffectSummary.Closure = .{};
    defer effects.deinit(allocator);
    try effects.effects.ensureUnusedCapacity(allocator, 1);
    effects.effects.appendAssumeCapacity(try EffectSummary.publish(allocator, &block, &ports));
    try std.testing.expectError(error.OutstandingAcquisitionReceipt, effects.projectBoundary(allocator, &.{}, 0, &.{}));

    var forwarding: EffectSummary.Closure = .{};
    defer forwarding.deinit(allocator);
    try forwarding.effects.ensureUnusedCapacity(allocator, 1);
    forwarding.effects.appendAssumeCapacity(try EffectSummary.publishIdentity(allocator, &ports));
    var observed = try std.DynamicBitSetUnmanaged.initEmpty(allocator, ports.len);
    defer observed.deinit(allocator);
    try forwarding.includeObservedPorts(allocator, &observed);
    try std.testing.expect(observed.isSet(0));
    try std.testing.expectError(error.OutstandingAcquisitionReceipt, forwarding.projectUnusedInputs(allocator, &.{}));

    block.operations.clearRetainingCapacity();
    try block.emit(allocator, receipt, .consume_receipt);
    var consume = try EffectSummary.publish(allocator, &block, &ports);
    defer consume.deinit(allocator);
    var consumed = try effects.then(allocator, &.{&consume});
    defer consumed.deinit(allocator);
    var projected = try consumed.projectBoundary(allocator, &.{}, 0, &.{});
    defer projected.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), projected.effects.items.len);
    try std.testing.expect(projected.effects.items[0].identity);
}

test "compositional receipt results require a vacant caller destination" {
    const allocator = std.testing.allocator;
    const receipt: Property = .{ .region = 0, .kind = .acquisition_receipt };
    const ports = [_]Property{receipt};
    var block: InstructionList = .{};
    defer block.deinit(allocator);
    try block.emit(allocator, receipt, .fresh);
    var callee = try EffectSummary.publish(allocator, &block, &ports);
    defer callee.deinit(allocator);
    const diagnostic: DiagnosticId = @enumFromInt(17);
    var call = try callee.composeCall(allocator, &ports, &.{0}, null, null, 0, diagnostic);
    defer call.deinit(allocator);

    var output: [1]EffectSummary.Value = undefined;
    try std.testing.expectEqual(.normal, try call.executeChecked(allocator, &.{0}, &.{.absent_receipt}, &output, 1));
    try std.testing.expect(output[0] == .acquisition_receipt);

    const outstanding: EffectSummary.Value = .{ .acquisition_receipt = .{ .invocation = 0, .name = 0 } };
    try std.testing.expectEqualDeep(
        EffectSummary.Outcome{ .failure = diagnostic },
        try call.executeChecked(allocator, &.{0}, &.{outstanding}, &output, 1),
    );
}

test "compositional storage selection keeps a shared destination across decisions" {
    const allocator = std.testing.allocator;
    const origin: Property = .{ .region = 0, .kind = .reference_origin };
    const ports = [_]Property{ origin, .{ .region = 0, .kind = .generation }, .{ .region = 1, .kind = .control } };
    var builder = try EffectSummary.Builder.init(allocator, &ports, null);
    errdefer builder.effect.deinit(allocator);
    defer builder.deinitScratch(allocator);
    const incoming = try builder.intern(allocator, .{ .input = 0 });
    const named = try builder.intern(allocator, .{ .storage_identity = 0 });
    const chosen = try builder.intern(allocator, .{ .select = .{
        .control = true,
        .read = 2,
        .write = 2,
        .value = incoming,
        .fallback = named,
    } });
    try builder.appendOutput(allocator, chosen);
    try builder.appendOutput(allocator, try builder.intern(allocator, .{ .input = 1 }));
    try builder.appendOutput(allocator, try builder.intern(allocator, .{ .input = 2 }));
    var effect = try builder.seal(allocator);
    defer effect.deinit(allocator);
    try std.testing.expectEqualDeep(EffectSummary.Target{ .region = 0, .bounded = false }, (try effect.selectedStorage(allocator, origin, .contents)).?);
}

test "compositional storage publication rejects duplicate backing destinations" {
    const allocator = std.testing.allocator;
    const ports = [_]Property{
        .{ .region = 0, .kind = .acquisition_origin },
        .{ .region = 1, .kind = .acquisition_origin },
    };
    var effect = try EffectSummary.publishIdentity(allocator, &ports);
    defer effect.deinit(allocator);
    const destination = ports[0..1];
    const diagnostic: DiagnosticId = @enumFromInt(0);
    try std.testing.expectError(error.ConflictingBackingBindings, effect.composeCall(allocator, destination, &.{ 0, 0 }, null, null, 0, diagnostic));
    try std.testing.expectError(error.ConflictingBackingBindings, effect.composeCall(allocator, destination, &.{ 0, 0 }, null, null, 1, diagnostic));
    // An input may expose only the current storage version, with no
    // acquisition provenance at its boundary.
    const partial = [_]Property{
        .{ .region = 0, .kind = .generation },
        .{ .region = 1, .kind = .acquisition_origin },
    };
    var partial_effect = try EffectSummary.publishIdentity(allocator, &partial);
    defer partial_effect.deinit(allocator);
    const shared = [_]Property{ partial[0], .{ .region = 0, .kind = .acquisition_origin } };
    try std.testing.expectError(error.ConflictingBackingBindings, partial_effect.composeCall(allocator, &shared, &.{ 0, 1 }, null, null, 1, diagnostic));
}

test "compositional storage establishment consumes one receipt and leaves bytes vacant" {
    const allocator = std.testing.allocator;
    const receipt: Property = .{ .region = 1, .kind = .acquisition_receipt };
    const outcome: Property = .{ .region = 1, .kind = .local_control };
    const ports = [_]Property{
        receipt,
        .{ .region = 0, .kind = .custody },
        .{ .region = 0, .kind = .generation },
        .{ .region = 0, .kind = .backing_valid },
        .{ .region = 0, .kind = .occupancy },
        .{ .region = 0, .kind = .authority },
        .{ .region = 0, .kind = .read_authority },
        .{ .region = 0, .kind = .acquisition_origin },
        outcome,
        .{ .region = 2, .kind = .reference_origin },
        .{ .region = 2, .kind = .generation_snapshot },
        .{ .region = 2, .kind = .backing_valid },
    };
    const missing: DiagnosticId = @enumFromInt(17);
    const occupied: DiagnosticId = @enumFromInt(18);
    var instructions: elementary.Instruction.Cursor = .{ .remaining = &.{.{
        .operation = .{ .establish_storage = .{ .receipt = receipt, .region = 0, .vacant = occupied } },
        .diagnostic = missing,
    }} };
    var establishment = try EffectSummary.publishInstructions(allocator, &ports, &instructions);
    defer establishment.deinit(allocator);
    const unavailable: DiagnosticId = @enumFromInt(23);
    var capture_stream: elementary.Instruction.Cursor = .{ .remaining = &.{.{
        .operation = .{ .observe = .{ .source = .current(0), .destination = 2 } },
        .diagnostic = unavailable,
    }} };
    var capture = try EffectSummary.publishInstructions(allocator, &ports, &capture_stream);
    defer capture.deinit(allocator);
    var effect = try establishment.then(allocator, &capture);
    defer effect.deinit(allocator);
    const mapping = [_]u32{ 1, 0, 0, 0, 0, 0, 0, 0, 1, 2, 2, 2 };
    const previous: EffectSummary.Value = .{ .generation = .{ .invocation = 0, .name = 0 } };
    var inputs = [_]EffectSummary.Value{
        .{ .acquisition_receipt = .{ .invocation = 0, .name = 0 } },
        .{ .custody = null },
        previous,
        .{ .boolean = false },
        .{ .boolean = false },
        .{ .boolean = false },
        .{ .boolean = false },
        .absent_receipt,
        .{ .boolean = false },
        .absent_observation,
        .absent_observation,
        .{ .boolean = false },
    };
    var outputs: [ports.len]EffectSummary.Value = undefined;
    try std.testing.expectEqualDeep(EffectSummary.Outcome{ .failure = unavailable }, try capture.executeChecked(allocator, &mapping, &inputs, &outputs, 1));
    try std.testing.expectEqual(.normal, try establishment.executeChecked(allocator, &mapping, &inputs, &outputs, 1));
    try std.testing.expectEqualDeep(EffectSummary.Value.absent_observation, outputs[9]);
    try std.testing.expectEqual(.normal, try effect.executeChecked(allocator, &mapping, &inputs, &outputs, 1));
    try std.testing.expectEqualDeep(EffectSummary.Value.absent_receipt, outputs[0]);
    try std.testing.expect(outputs[1].custody != null);
    try std.testing.expect(!std.meta.eql(previous, outputs[2]));
    try std.testing.expect(outputs[3].boolean);
    try std.testing.expect(!outputs[4].boolean);
    try std.testing.expect(outputs[5].boolean and outputs[6].boolean);
    try std.testing.expectEqualDeep(inputs[0], outputs[7]);
    try std.testing.expectEqualDeep(EffectSummary.Value{ .reference_origin = 0 }, outputs[9]);
    try std.testing.expectEqualDeep(outputs[2], outputs[10]);
    try std.testing.expect(outputs[11].boolean);

    // Reusing the backing coordinate after a generation change must not
    // validate the original observation.
    var renew: InstructionList = .{};
    defer renew.deinit(allocator);
    try renew.emit(allocator, ports[2], .fresh);
    const temporal: DiagnosticId = @enumFromInt(20);
    const access: elementary.Instruction = .{ .operation = .{ .access_observation = .{
        .source = .stored(ports[9].region),
        .use = .{ .read = .{
            .validation = .{ .backing = occupied, .temporal = temporal },
            .authority = occupied,
            .occupancy = missing,
        } },
    } } };
    var uninitialized = try effect.thenInstructions(allocator, &.{access});
    defer uninitialized.deinit(allocator);
    try std.testing.expectEqualDeep(EffectSummary.Outcome{ .failure = missing }, try uninitialized.executeChecked(allocator, &mapping, &inputs, &outputs, 1));
    var observe = access;
    observe.operation.access_observation.use = .{ .observe = access.operation.access_observation.use.read.validation };
    // A lifetime dependency can be captured before the backing bytes are
    // initialized, and does not change any reaching storage version.
    var observed = try effect.thenInstructions(allocator, &.{observe});
    defer observed.deinit(allocator);
    try std.testing.expectEqual(.normal, try observed.executeChecked(allocator, &mapping, &inputs, &outputs, 1));
    try std.testing.expect(!outputs[4].boolean);

    // A live region can still be on loan. Custody alone does not permit
    // release, even when the region contains no initialized payload.
    const denied: DiagnosticId = @enumFromInt(24);
    var release_access = access;
    const demand = &release_access.operation.access_observation;
    demand.source = .current(ports[2].region);
    demand.use.read.occupancy = null;
    demand.use.read.write_authority = denied;
    demand.use.read.consume = .{ .storage = occupied };
    var entry = try EffectSummary.publishIdentity(allocator, &ports);
    defer entry.deinit(allocator);
    var checked_release = try entry.thenInstructions(allocator, &.{release_access});
    defer checked_release.deinit(allocator);
    var live_input = outputs;
    for ([_]bool{ false, true }) |writable| {
        live_input[5].boolean = writable;
        const expected: EffectSummary.Outcome = if (writable) .normal else .{ .failure = denied };
        try std.testing.expectEqualDeep(expected, try checked_release.executeChecked(allocator, &mapping, &live_input, &outputs, 2));
        if (writable) try std.testing.expect(outputs[1].custody == null and !outputs[3].boolean);
    }

    var initialize: InstructionList = .{};
    defer initialize.deinit(allocator);
    try initialize.emit(allocator, ports[4], .{ .set = true });
    var initialization = try EffectSummary.publish(allocator, &initialize, &ports);
    defer initialization.deinit(allocator);
    var initialized = try effect.then(allocator, &initialization);
    defer initialized.deinit(allocator);
    var live = try initialized.thenInstructions(allocator, &.{access});
    defer live.deinit(allocator);
    try std.testing.expectEqual(.normal, try live.executeChecked(allocator, &mapping, &inputs, &outputs, 1));

    // Give the caller its own coordinates and a different port order.
    // The returned observation must select the caller's backing versions.
    var caller_ports: [ports.len]Property = undefined;
    var binding: [ports.len]u32 = undefined;
    var caller_mapping: [ports.len]u32 = undefined;
    var caller_input: [ports.len]EffectSummary.Value = undefined;
    for (ports, 0..) |property, port| {
        const actual = ports.len - 1 - port;
        caller_ports[actual] = .{ .region = property.region + 10, .kind = property.kind };
        binding[port] = @intCast(actual);
        caller_mapping[actual] = mapping[port] + 10;
        caller_input[actual] = inputs[port];
    }
    var publication = EffectSummary.Closure{};
    defer publication.deinit(allocator);
    try publication.effects.ensureUnusedCapacity(allocator, 1);
    publication.effects.appendAssumeCapacity(initialized.share());
    // The backing identity and observation are results. Projection must
    // retain their connection without treating it as an entry value.
    var projected = try publication.projectBoundary(allocator, &ports, 9, &.{});
    defer projected.deinit(allocator);

    var caller = try projected.effects.items[0].composeCall(allocator, &caller_ports, &binding, null, null, 9, null);
    defer caller.deinit(allocator);
    try std.testing.expectEqualDeep(EffectSummary.Target{ .region = 10, .bounded = false }, (try caller.selectedStorage(allocator, caller_ports[binding[9]], .contents)).?);
    var caller_access = access;
    caller_access.operation.access_observation.source = .stored(caller_ports[binding[9]].region);
    var caller_live = try caller.thenInstructions(allocator, &.{caller_access});
    defer caller_live.deinit(allocator);
    try std.testing.expectEqual(.normal, try caller_live.executeChecked(allocator, &caller_mapping, &caller_input, &outputs, 1));
    try std.testing.expectEqualDeep(EffectSummary.Value{ .reference_origin = 10 }, outputs[binding[9]]);
    const result_vacancy: DiagnosticId = @enumFromInt(22);
    const prepare_ops = [_]elementary.Instruction{
        .{ .operation = .{ .property = .{ .target = ports[1], .action = .clear_custody } } },
        .{ .operation = .{ .property = .{ .target = ports[3], .action = .{ .set = false } } } },
        .{ .operation = .{ .property = .{ .target = ports[4], .action = .{ .set = false } } } },
    };
    var prepare_stream: elementary.Instruction.Cursor = .{ .remaining = &prepare_ops };
    var prepare = try EffectSummary.publishInstructions(allocator, &ports, &prepare_stream);
    defer prepare.deinit(allocator);
    var internal = try prepare.then(allocator, &initialized);
    defer internal.deinit(allocator);
    var publishing_call = try internal.composeCall(allocator, &caller_ports, &binding, null, null, 1, result_vacancy);
    defer publishing_call.deinit(allocator);
    try std.testing.expectEqual(.normal, try publishing_call.executeChecked(allocator, &caller_mapping, &caller_input, &outputs, 1));
    caller_input[binding[1]] = .{ .custody = 42 };
    try std.testing.expectEqualDeep(EffectSummary.Outcome{ .failure = result_vacancy }, try publishing_call.executeChecked(allocator, &caller_mapping, &caller_input, &outputs, 1));
    caller_input[binding[1]] = .{ .custody = null };
    caller_input[binding[4]] = .{ .boolean = true };
    try std.testing.expectEqualDeep(EffectSummary.Outcome{ .failure = result_vacancy }, try publishing_call.executeChecked(allocator, &caller_mapping, &caller_input, &outputs, 1));
    caller_input[binding[4]] = .{ .boolean = false };
    caller_input[binding[3]] = .{ .boolean = true };
    try std.testing.expectEqualDeep(EffectSummary.Outcome{ .failure = result_vacancy }, try publishing_call.executeChecked(allocator, &caller_mapping, &caller_input, &outputs, 1));
    try std.testing.expectEqualDeep(EffectSummary.Outcome{ .failure = occupied }, try caller_live.executeChecked(allocator, &caller_mapping, &caller_input, &outputs, 1));

    var renewal = try EffectSummary.publish(allocator, &renew, &ports);
    defer renewal.deinit(allocator);
    var renewed = try effect.then(allocator, &renewal);
    defer renewed.deinit(allocator);
    var stale = try renewed.thenInstructions(allocator, &.{access});
    defer stale.deinit(allocator);
    try std.testing.expectEqualDeep(EffectSummary.Outcome{ .failure = temporal }, try stale.executeChecked(allocator, &mapping, &inputs, &outputs, 1));

    var stale_dependency = try renewed.thenInstructions(allocator, &.{observe});
    defer stale_dependency.deinit(allocator);
    try std.testing.expectEqualDeep(EffectSummary.Outcome{ .failure = temporal }, try stale_dependency.executeChecked(allocator, &mapping, &inputs, &outputs, 1));

    const release_error: DiagnosticId = @enumFromInt(21);
    var release_stream: elementary.Instruction.Cursor = .{ .remaining = &.{.{
        .operation = .{ .retire_storage = 0 },
        .diagnostic = release_error,
    }} };
    var release = try EffectSummary.publishInstructions(allocator, &ports, &release_stream);
    defer release.deinit(allocator);
    var occupied_release = try initialized.then(allocator, &release);
    defer occupied_release.deinit(allocator);
    try std.testing.expectEqualDeep(EffectSummary.Outcome{ .failure = release_error }, try occupied_release.executeChecked(allocator, &mapping, &inputs, &outputs, 1));
    var retired = try effect.then(allocator, &release);
    defer retired.deinit(allocator);
    try std.testing.expectEqual(.normal, try retired.executeChecked(allocator, &mapping, &inputs, &outputs, 1));
    try std.testing.expectEqualDeep(EffectSummary.Value{ .custody = null }, outputs[1]);
    try std.testing.expect(!outputs[3].boolean and !outputs[4].boolean);
    try std.testing.expect(!outputs[5].boolean and !outputs[6].boolean);
    try std.testing.expect(effect.outstandingDisposition(1).? == error.OutstandingCustody);
    for (0..ports.len) |port| try std.testing.expect(retired.outstandingDisposition(port) == null);
    var end_stream: elementary.Instruction.Cursor = .{ .remaining = &.{.{
        .operation = .{ .end_storage_lifetime = .{ .region = 0 } },
        .diagnostic = release_error,
    }} };
    var end = try EffectSummary.publishInstructions(allocator, &ports, &end_stream);
    defer end.deinit(allocator);
    var ended = try initialized.then(allocator, &end);
    defer ended.deinit(allocator);
    try std.testing.expectEqual(.normal, try ended.executeChecked(allocator, &mapping, &inputs, &outputs, 1));
    try std.testing.expect(outputs[1].custody != null and outputs[4].boolean);
    try std.testing.expect(!outputs[3].boolean and !outputs[5].boolean and !outputs[6].boolean);
    try std.testing.expect(ended.outstandingDisposition(1).? == error.OutstandingCustody);
    var ended_observation = try ended.thenInstructions(allocator, &.{observe});
    defer ended_observation.deinit(allocator);
    try std.testing.expectEqualDeep(EffectSummary.Outcome{ .failure = occupied }, try ended_observation.executeChecked(allocator, &mapping, &inputs, &outputs, 1));
    var end_empty = try effect.then(allocator, &end);
    defer end_empty.deinit(allocator);
    var disposed = try end_empty.then(allocator, &release);
    defer disposed.deinit(allocator);
    try std.testing.expectEqual(.normal, try disposed.executeChecked(allocator, &mapping, &inputs, &outputs, 1));
    try std.testing.expect(outputs[1].custody == null and !outputs[4].boolean);
    var capture_after_release = try retired.then(allocator, &capture);
    defer capture_after_release.deinit(allocator);
    try std.testing.expectEqualDeep(EffectSummary.Outcome{ .failure = unavailable }, try capture_after_release.executeChecked(allocator, &mapping, &inputs, &outputs, 1));
    var after_release = try retired.thenInstructions(allocator, &.{access});
    defer after_release.deinit(allocator);
    try std.testing.expectEqualDeep(EffectSummary.Outcome{ .failure = occupied }, try after_release.executeChecked(allocator, &mapping, &inputs, &outputs, 1));
    var double_release = try retired.then(allocator, &release);
    defer double_release.deinit(allocator);
    try std.testing.expectEqualDeep(EffectSummary.Outcome{ .failure = release_error }, try double_release.executeChecked(allocator, &mapping, &inputs, &outputs, 1));

    var counterfeit: elementary.Instruction.Cursor = .{ .remaining = &.{.{
        .operation = .{ .property = .{ .target = receipt, .source = ports[7], .action = .copy } },
    }} };
    try std.testing.expectError(error.InvalidProperty, EffectSummary.publishInstructions(allocator, &ports, &counterfeit));

    var consume_origin: elementary.Instruction.Cursor = .{ .remaining = &.{.{
        .operation = .{ .property = .{ .target = ports[7], .action = .consume_receipt } },
    }} };
    try std.testing.expectError(error.InvalidProperty, EffectSummary.publishInstructions(allocator, &ports, &consume_origin));

    var repeated = try effect.then(allocator, &effect);
    defer repeated.deinit(allocator);
    try std.testing.expectEqualDeep(EffectSummary.Outcome{ .failure = missing }, try repeated.executeChecked(allocator, &mapping, &inputs, &outputs, 1));
    var identity = try EffectSummary.publishIdentity(allocator, &ports);
    defer identity.deinit(allocator);
    var acquisitions = try identity.acquireOnInterface(allocator, outcome, receipt, @enumFromInt(19));
    defer for (&acquisitions) |*acquisition| acquisition.deinit(allocator);

    const receipt_input = inputs[0];
    inputs[0] = .absent_receipt;
    var acquired = try acquisitions[1].then(allocator, &effect);
    defer acquired.deinit(allocator);
    try std.testing.expectEqual(.normal, try acquired.executeChecked(allocator, &mapping, &inputs, &outputs, 1));
    try std.testing.expect(outputs[8].boolean);
    try std.testing.expect(outputs[7] == .acquisition_receipt);
    try std.testing.expectEqualDeep(EffectSummary.Value.absent_receipt, outputs[0]);

    try std.testing.expectEqual(.normal, try acquisitions[0].executeChecked(allocator, &mapping, &inputs, &outputs, 1));
    try std.testing.expectEqualDeep(&inputs, &outputs);

    var invalid_establishment = try acquisitions[0].then(allocator, &effect);
    defer invalid_establishment.deinit(allocator);
    try std.testing.expectEqualDeep(EffectSummary.Outcome{ .failure = missing }, try invalid_establishment.executeChecked(allocator, &mapping, &inputs, &outputs, 1));
    var acquired_and_released = try acquired.then(allocator, &release);
    defer acquired_and_released.deinit(allocator);
    // Reuse a vacant backing coordinate while keeping the old observation.
    // The address and backing validity can agree across these lifetimes.
    var reacquired_receipt = try acquired_and_released.then(allocator, &acquisitions[1]);
    defer reacquired_receipt.deinit(allocator);
    var reused = try reacquired_receipt.then(allocator, &establishment);
    defer reused.deinit(allocator);
    try std.testing.expectEqual(.normal, try reused.executeChecked(allocator, &mapping, &inputs, &outputs, 1));
    try std.testing.expect(outputs[3].boolean);
    try std.testing.expectEqualDeep(outputs[9], outputs[9]);
    try std.testing.expect(!std.meta.eql(outputs[2], outputs[10]));

    var stale_after_reuse = try reused.thenInstructions(allocator, &.{observe});
    defer stale_after_reuse.deinit(allocator);
    try std.testing.expectEqualDeep(EffectSummary.Outcome{ .failure = temporal }, try stale_after_reuse.executeChecked(allocator, &mapping, &inputs, &outputs, 1));

    var recaptured = try reused.then(allocator, &capture);
    defer recaptured.deinit(allocator);
    var live_after_reuse = try recaptured.thenInstructions(allocator, &.{observe});
    defer live_after_reuse.deinit(allocator);
    try std.testing.expectEqual(.normal, try live_after_reuse.executeChecked(allocator, &mapping, &inputs, &outputs, 1));

    const iterations = [_]*const EffectSummary{ &acquisitions[0], &acquired_and_released };
    var closure = try EffectSummary.closeLoop(allocator, &ports, &iterations, &.{&identity});
    defer closure.deinit(allocator);
    var exits: std.ArrayList(*const EffectSummary) = .empty;
    defer exits.deinit(allocator);
    for (closure.effects.items) |*exit| try exits.append(allocator, exit);
    try std.testing.expect(try EffectSummary.coversIterations(allocator, &iterations, exits.items));

    inputs[0] = receipt_input;
    inputs[4] = .{ .boolean = true };
    try std.testing.expectEqualDeep(EffectSummary.Outcome{ .failure = occupied }, try effect.executeChecked(allocator, &mapping, &inputs, &outputs, 1));
    inputs[4] = .{ .boolean = false };
    inputs[3] = .{ .boolean = true };
    try std.testing.expectEqualDeep(EffectSummary.Outcome{ .failure = occupied }, try effect.executeChecked(allocator, &mapping, &inputs, &outputs, 1));
}

test "compositional publication selects storage by identity and checks the hidden remainder" {
    const a = std.testing.allocator;
    const external: Property = .{ .region = 0, .kind = .authority };
    const storage: Property = .{ .region = Property.lexicalRegion(1), .kind = .reference_origin };
    const result: Property = .{ .region = 1, .kind = .reference_origin };
    const local: Property = .{ .region = Property.lexicalRegion(2), .kind = .custody };
    const ports = [_]Property{ external, local, storage, result };
    const selected = [_]Property{ external, result, storage };
    var block: InstructionList = .{};
    defer block.deinit(a);
    try block.emit(a, external, .{ .require = true });
    block.operations.items[0].diagnostic = @enumFromInt(42);
    try block.emit(a, storage, .name_lexical_storage);
    try block.emitFrom(a, result, storage, .copy);
    try block.emit(a, local, .clear_custody);
    inline for (.{ false, true }) |live| {
        if (live) try block.emit(a, local, .acquire_custody);
        var closure: EffectSummary.Closure = .{};
        defer closure.deinit(a);
        try closure.effects.ensureUnusedCapacity(a, 1);
        closure.effects.appendAssumeCapacity(try EffectSummary.publish(a, &block, &ports));
        if (live) {
            try std.testing.expectError(error.OutstandingCustody, closure.projectBoundary(a, &selected, 1, &.{}));
        } else {
            try std.testing.expectError(error.UnpublishedStorageIdentity, closure.projectBoundary(a, selected[0..2], 1, &.{}));
            try std.testing.expectError(error.InvalidInterface, closure.projectBoundary(a, &.{ external, result, result }, 1, &.{}));
            var publication = try closure.projectBoundary(a, &selected, 1, &.{});
            defer publication.deinit(a);
            try std.testing.expectEqual(1, publication.effects.items.len);
            const effect = &publication.effects.items[0];
            const mapping = [_]u32{ 0, 3, 7 };
            var input = [_]EffectSummary.Value{ .{ .boolean = true }, .absent_observation, .absent_observation };
            var output: [3]EffectSummary.Value = undefined;
            try std.testing.expect(try effect.executeChecked(a, &mapping, &input, &output, 1) == .normal);
            try std.testing.expectEqualDeep(EffectSummary.Value{ .reference_origin = 7 }, output[1]);
            input[0].boolean = false;
            const denied = try effect.executeChecked(a, &mapping, &input, &output, 1);
            try std.testing.expectEqual(@as(DiagnosticId, @enumFromInt(42)), denied.failure);
        }
    }
}

test "compositional lexical storage identity comes from its position" {
    const allocator = std.testing.allocator;
    const result: Property = .{ .region = 0, .kind = .reference_origin };
    const storage: Property = .{ .region = Property.lexicalRegion(1), .kind = .reference_origin };
    const ports = [_]Property{ result, storage };
    var block: InstructionList = .{};
    defer block.deinit(allocator);
    try block.emit(allocator, storage, .name_lexical_storage);
    try block.emitFrom(allocator, result, storage, .copy);
    var effect = try EffectSummary.publish(allocator, &block, &ports);
    defer effect.deinit(allocator);

    var closure = EffectSummary.Closure{};
    defer closure.deinit(allocator);
    try closure.effects.ensureUnusedCapacity(allocator, 1);
    closure.effects.appendAssumeCapacity(effect.share());
    try std.testing.expectError(error.UnpublishedStorageIdentity, closure.projectBoundary(allocator, &.{result}, 0, &.{}));

    var output: [2]EffectSummary.Value = undefined;
    try std.testing.expectEqual(.normal, try effect.executeChecked(allocator, &.{ 0, 7 }, &.{ .absent_observation, .absent_observation }, &output, 1));
    try std.testing.expectEqualDeep(EffectSummary.Value{ .reference_origin = 7 }, output[0]);
}

test "compositional check indexing preserves distinct producers" {
    const allocator = std.testing.allocator;
    var builder: EffectSummary.Builder = .{};
    defer builder.inequalities.deinit(allocator);
    defer builder.checked_predicates.deinit(allocator);
    defer builder.check_hashes.deinit(allocator);
    const first: EffectSummary.Check = .{
        .operand = @enumFromInt(2),
        .other = @enumFromInt(3),
        .origin = null,
        .expected = false,
    };
    try std.testing.expect(!try builder.knownUnequal(allocator, first));
    var second = first;
    second.operand = @enumFromInt(4);
    try std.testing.expect(!try builder.knownUnequal(allocator, second));
    second.operand = first.other.?;
    second.other = first.operand;
    second.expected = true;
    try std.testing.expect(try builder.knownUnequal(allocator, second));
}

test "compositional frame keeps independent choices linear and expands only the requested group" {
    const a = std.testing.allocator;
    var ports: [12]Property = undefined;
    for (&ports, 0..) |*port, i| port.* = .{ .region = @intCast(i), .kind = .variant_tag };
    var index = try EffectSummary.indexPorts(a, &ports);
    defer index.deinit(a);
    var paths: EffectSummary.Closure = .{};
    defer paths.deinit(a);
    try paths.effects.ensureTotalCapacity(a, 2);
    paths.effects.appendAssumeCapacity(try EffectSummary.publishIdentity(a, &ports));
    for (ports) |port| {
        var prefix = paths.effects.pop().?;
        defer prefix.deinit(a);
        for ([_]bool{ true, false }) |value| {
            const set = elementary.Instruction{ .operation = .{ .property = .{ .target = port, .action = .{ .set = value } } } };
            paths.effects.appendAssumeCapacity(try prefix.thenInstructions(a, &.{set}));
        }
        try EffectSummary.ValueChoice.factor(a, &paths, 0, &index);
        try std.testing.expectEqual(1, paths.effects.items.len);
        // Two constants, one shared two-row column, one input or
        // projection per private slot, independent of branch history.
        try std.testing.expectEqual(4 + ports.len, paths.effects.items[0].nodes.items.len);
    }
    const guard = elementary.Instruction{ .operation = .{ .property = .{ .target = ports[5], .action = .{ .require = true } } } };
    const S = EffectSummary;
    const edge: S.FlowEdge = .{ .target = 1, .accesses = &.{guard} };
    const source = &paths.effects.items[0];
    var request: ?S.Draw.Request = null;
    // Touching all the slots need not query even one of them.
    var reset: [ports.len]elementary.Instruction = undefined;
    for (ports, &reset) |port, *op|
        op.* = .{ .operation = .{ .property = .{ .target = port, .action = .{ .set = false } } } };
    const overwrite: S.FlowEdge = .{ .target = 1, .accesses = &reset };
    var reduced = (try overwrite.applyPath(a, source, &.{}, false, &request)).?;
    defer reduced.effect.deinit(a);
    try std.testing.expect(request == null and !reduced.effect.has_draws);
    try std.testing.expectEqual(2, reduced.effect.nodes.items.len);
    try std.testing.expectError(error.ResolveDraw, edge.applyPath(a, source, &.{}, false, &request));
    var refinements: S.Draw.Refinements = .{ .first = null };
    defer refinements.deinit(a);
    try refinements.demand(a, source, request.?);
    for (0..2) |i| {
        var path = (try refinements.next(a)).?;
        defer path.deinit(a);
        try std.testing.expect(path.exitIsBooleanConstant(5, i == 0));
        try std.testing.expectEqual(3 + ports.len, path.nodes.items.len);
    }
    try std.testing.expect(try refinements.next(a) == null);
}

test "compositional return checks the selected input even when its result dies" {
    const S = EffectSummary;
    const a = std.testing.allocator;
    const ports = [_]Property{
        .{ .region = 0, .kind = .control },
        .{ .region = 1, .kind = .control },
        .{ .region = 2, .kind = .variant_tag },
    };
    const failed: DiagnosticId = @enumFromInt(17);
    var identity = try S.publishIdentity(a, &ports);
    defer identity.deinit(a);
    var builder = try S.Builder.open(a, &identity);
    defer builder.deinit(a);
    const name = try builder.freshName();
    const selected = try S.Draw.project(&builder, a, name, 0, builder.effect.outputs.items[0..2]);
    try std.testing.expect(try builder.recordCheck(a, .{ .operand = selected, .expected = true, .origin = failed }));
    builder.effect.outputs.items[2] = try S.Draw.project(&builder, a, name, 0, &.{ .yes, .no });
    var graph = try builder.freeze(a);
    defer graph.deinit(a);
    try std.testing.expectEqual(1, graph.checks.items.len);
    var wrapper = try S.closeFlow(a, &ports, &.{ &.{.{ .target = 1, .effect = &graph }}, &.{} }, 0, 1);
    defer wrapper.deinit(a);
    try std.testing.expectEqual(1, wrapper.effects.items.len);
    for (0..2) |results| {
        var exported = try wrapper.projectBoundary(a, ports[0 .. 2 + results], 2, &.{});
        defer exported.deinit(a);
        const summary = &exported.effects.items[0];
        try std.testing.expect(summary.has_draws);
        for (0..4) |bits| {
            const x = bits & 1 != 0;
            const y = bits & 2 != 0;
            const binding = [_]u32{ S.literalControlBinding(x), S.literalControlBinding(y), 0 };
            const call: S.FlowEdge = .{ .target = 1, .effect = summary, .call_transition = .{
                .coordinates = binding[0 .. 2 + results],
                .origins = &.{},
                .input_count = 2,
            } };
            var caller = try S.closeFlow(a, ports[2..], &.{ &.{call}, &.{} }, 0, 1);
            defer caller.deinit(a);
            var success = false;
            var failure = false;
            for (caller.effects.items) |*path| {
                if (path.has_normal_exit) {
                    success = true;
                    if (results != 0 and x != y) try std.testing.expect(path.exitIsBooleanConstant(0, x));
                } else {
                    try std.testing.expectEqual(failed, path.checks.getLast().origin.?);
                    failure = true;
                }
            }
            try std.testing.expectEqual(x or y, success);
            try std.testing.expectEqual(!x or !y, failure);
        }
    }
}

test "compositional return binds independent calls only when their continuation distinguishes them" {
    const S = EffectSummary;
    const a = std.testing.allocator;
    const flags = [_]Property{
        .{ .region = 0, .kind = .variant_tag },
        .{ .region = 1, .kind = .variant_tag },
    };
    const exits = [_]S.FlowEdge{
        .{ .target = 1, .accesses = &.{.{ .operation = .{ .property = .{ .target = flags[0], .action = .{ .set = true } } } }} },
        .{ .target = 1, .accesses = &.{.{ .operation = .{ .property = .{ .target = flags[0], .action = .{ .set = false } } } }} },
    };
    var callee = try S.closeFlow(a, flags[0..1], &.{ &exits, &.{} }, 0, 1);
    defer callee.deinit(a);
    try callee.factorResults(a, 1);
    try std.testing.expectEqual(1, callee.effects.items.len);
    const toss = &callee.effects.items[0];
    const first = S.FlowEdge{ .target = 1, .effect = toss, .call_transition = .{
        .coordinates = &.{0},
        .input_count = 0,
        .origins = &.{},
    } };
    var second = S.FlowEdge{ .target = 2, .effect = toss, .call_transition = .{
        .coordinates = &.{1},
        .input_count = 0,
        .origins = &.{},
    } };
    var both = try S.closeFlow(a, &flags, &.{ &.{first}, &.{second}, &.{} }, 0, 2);
    defer both.deinit(a);
    try std.testing.expectEqual(1, both.effects.items.len);
    const pair = &both.effects.items[0];
    try std.testing.expect(pair.nodes.items[@intFromEnum(pair.outputs.items[0])].draw.name !=
        pair.nodes.items[@intFromEnum(pair.outputs.items[1])].draw.name);

    // Check both directions of replay. A shared binder would suppress
    // the only successful path, which requires opposite answers.
    for (0..2) |i| {
        const checks = [_]elementary.Instruction{
            .{ .operation = .{ .property = .{ .target = flags[i], .action = .{ .require = true } } }, .diagnostic = @enumFromInt(12) },
            .{ .operation = .{ .property = .{ .target = flags[1 - i], .action = .{ .require = false } } }, .diagnostic = @enumFromInt(13) },
        };
        second.call_transition.?.continuation = &checks;
        var observed = try S.closeFlow(a, &flags, &.{ &.{first}, &.{second}, &.{} }, 0, 2);
        defer observed.deinit(a);
        var seen = std.StaticBitSet(3).initEmpty();
        for (observed.effects.items) |*effect| {
            if (effect.has_normal_exit) {
                try std.testing.expect(effect.exitIsBooleanConstant(i, true));
                try std.testing.expect(effect.exitIsBooleanConstant(1 - i, false));
                seen.set(2);
            } else seen.set(@intFromEnum(effect.checks.getLast().origin.?) - 12);
        }
        try std.testing.expectEqual(3, seen.count());
    }
}

test "compositional frame keeps independent private outcomes correlated until their first use" {
    const a = std.testing.allocator;
    const Edge = EffectSummary.FlowEdge;
    const tag: Property = .{ .region = 1, .kind = .variant_tag };
    const flag: Property = .{ .region = 2, .kind = .local_control };
    const token: Property = .{ .region = Property.lexicalRegion(0), .kind = .custody };
    const occupied: Property = .{ .region = token.region, .kind = .occupancy };
    const address: Property = .{ .region = token.region, .kind = .reference_origin };
    const ports = [_]Property{ tag, flag, token, occupied, address };
    const diagnostic: DiagnosticId = @enumFromInt(17);
    const yes = [_]elementary.Instruction{
        .{ .operation = .{ .property = .{ .target = tag, .action = .{ .set = true } } } },
        .{ .operation = .{ .property = .{ .target = occupied, .action = .{ .set = true } } } },
        .{ .operation = .{ .property = .{ .target = token, .action = .clear_custody } } },
        .{ .operation = .{ .property = .{ .target = token, .action = .acquire_custody } }, .diagnostic = diagnostic },
    };
    const no = [_]elementary.Instruction{
        .{ .operation = .{ .property = .{ .target = tag, .action = .{ .set = false } } } },
        .{ .operation = .{ .property = .{ .target = occupied, .action = .{ .set = false } } } },
        .{ .operation = .{ .property = .{ .target = token, .action = .clear_custody } } },
    };
    var yes_stream: elementary.Instruction.Cursor = .{ .remaining = &yes };
    var present = try EffectSummary.publishInstructions(a, &ports, &yes_stream);
    defer present.deinit(a);
    var no_stream: elementary.Instruction.Cursor = .{ .remaining = &no };
    var empty = try EffectSummary.publishInstructions(a, &ports, &no_stream);
    defer empty.deinit(a);
    const Choice = EffectSummary.ValueChoice;
    // The discriminant is public in one interface and private in the other.
    try std.testing.expect(try Choice.merge(a, &present, &empty, 1, null) == null);
    var packed_pair = (try Choice.merge(a, &present, &empty, 0, null)).?;
    defer packed_pair.deinit(a);
    try std.testing.expect(try packed_pair.exitProvesFreshCustody(a, 2, 0));
    try std.testing.expect(!try packed_pair.exitProvesFreshCustody(a, 2, null));
    try std.testing.expect(!try packed_pair.exitProvesVacantCustody(a, 2, 0));
    for ([_]*const EffectSummary{ &present, &empty }, 0..) |path, i| {
        var recovered = try packed_pair.nodes.items[@intFromEnum(packed_pair.outputs.items[0])].draw.bind(a, &packed_pair, i);
        defer recovered.deinit(a);
        try std.testing.expect(try path.sameEffect(a, &recovered));
        try std.testing.expect(!recovered.has_draws);
    }

    // Once the place has an address, a use need not name its slot.
    const save = elementary.Instruction{ .operation = .{ .property = .{ .target = address, .action = .name_lexical_storage } } };
    var saved = try present.thenInstructions(a, &.{save});
    defer saved.deinit(a);
    var vacant = try empty.thenInstructions(a, &.{save});
    defer vacant.deinit(a);
    try std.testing.expect(try Choice.merge(a, &saved, &vacant, 0, null) == null);

    // No consumer can interpret an unresolved sum as evidence.
    const drop = elementary.Instruction{ .operation = .{ .property = .{ .target = token, .action = .destroy_custody } }, .diagnostic = diagnostic };
    try std.testing.expectError(error.InvalidInterface, packed_pair.thenInstructions(a, &.{drop}));

    // The second decision can be observed independently, followed by
    // a published edge that requires both occupancy and custody.
    const first = [_]Edge{ .{ .target = 1, .effect = &present }, .{ .target = 1, .effect = &empty } };
    const second = [_]Edge{
        .{ .target = 2, .accesses = &.{.{ .operation = .{ .property = .{ .target = flag, .action = .{ .set = true } } } }} },
        .{ .target = 2, .accesses = &.{.{ .operation = .{ .property = .{ .target = flag, .action = .{ .set = false } } } }} },
    };
    for ([_]bool{ true, false }) |active| for ([_]bool{ true, false }) |other| {
        const observe = [_]elementary.Instruction{
            .{ .operation = .{ .property = .{ .target = flag, .action = .{ .require = other } } } },
            .{ .operation = .{ .property = .{ .target = flag, .action = .{ .set = false } } } },
        };
        const consume = [_]elementary.Instruction{
            .{ .operation = .{ .property = .{ .target = tag, .action = .{ .require = active } } } },
            .{ .operation = .{ .property = .{ .target = occupied, .action = .{ .require = active } } }, .diagnostic = diagnostic },
            .{ .operation = .{ .property = .{ .target = token, .action = .{ .require_available = active } } }, .diagnostic = diagnostic },
        };
        var consume_stream: elementary.Instruction.Cursor = .{ .remaining = &consume };
        var check = try EffectSummary.publishInstructions(a, &ports, &consume_stream);
        defer check.deinit(a);
        const flow = [_][]const Edge{ &first, &second, &.{.{ .target = 3, .accesses = &observe }}, &.{.{ .target = 4, .effect = &check }}, &.{} };
        var explicit = try EffectSummary.closeFlow(a, &ports, &flow, 0, 4);
        defer explicit.deinit(a);
        var reduced = try EffectSummary.closeFrame(a, &ports, 0, &flow, 0, 4);
        defer reduced.deinit(a);
        try std.testing.expectEqual(1, explicit.effects.items.len);
        try std.testing.expectEqual(1, reduced.effects.items.len);
        const result = &reduced.effects.items[0];
        try std.testing.expect(!result.has_draws);
        try std.testing.expect(try result.sameEffect(a, &explicit.effects.items[0]));
        var after = try result.thenInstructions(a, &.{drop});
        defer after.deinit(a);
        try std.testing.expectEqual(active, after.has_normal_exit);
        if (active) {
            var twice = try after.thenInstructions(a, &.{drop});
            defer twice.deinit(a);
            try std.testing.expect(!twice.has_normal_exit);
            try std.testing.expectEqual(diagnostic, twice.checks.getLast().origin.?);
        }
    };
}

test "compositional frame retains a private choice across a cycle and preserves failures before divergence" {
    const a = std.testing.allocator;
    const Edge = EffectSummary.FlowEdge;
    const flag: Property = .{ .region = 1, .kind = .local_control };
    const ports = [_]Property{flag};
    const first = [_]Edge{
        .{ .target = 1, .accesses = &.{.{ .operation = .{ .property = .{ .target = flag, .action = .{ .set = true } } } }} },
        .{ .target = 1, .accesses = &.{.{ .operation = .{ .property = .{ .target = flag, .action = .{ .set = false } } } }} },
    };
    var identity = try EffectSummary.publishIdentity(a, &ports);
    defer identity.deinit(a);
    // One arm uses the flag and stops. The other reaches the exit with
    // just one graph, but that graph still represents both outcomes.
    const bypass = [_][]const Edge{
        &first,
        &.{ .{ .target = 2, .effect = &identity }, .{ .target = 3, .effect = &identity } },
        &.{.{ .target = 4, .accesses = &.{
            .{ .operation = .{ .property = .{ .target = flag, .action = .{ .require = true } } } },
            .{ .operation = .stop },
        } }},
        &.{},
        &.{},
    };
    var bypassed = try EffectSummary.closeFrame(a, &ports, 0, &bypass, 0, 3);
    defer bypassed.deinit(a);
    try std.testing.expectEqual(1, bypassed.effects.items.len);
    try std.testing.expect(bypassed.effects.items[0].has_normal_exit and !bypassed.effects.items[0].has_draws);

    const failed: DiagnosticId = @enumFromInt(21);
    const flow = [_][]const Edge{
        &first,
        &.{.{ .target = 2, .effect = &identity }},
        &.{.{ .target = 3, .effect = &identity }},
        &.{.{ .target = 3, .accesses = &.{.{ .operation = .{ .property = .{ .target = flag, .action = .{ .require = true } } }, .diagnostic = failed }} }},
        &.{},
    };
    var closed = try EffectSummary.closeFrame(a, &ports, 0, &flow, 0, 4);
    defer closed.deinit(a);
    try std.testing.expectEqual(1, closed.effects.items.len);
    const failure = &closed.effects.items[0];
    try std.testing.expect(!failure.has_normal_exit and !failure.has_draws);
    try std.testing.expectEqual(failed, failure.checks.getLast().origin.?);
}

test "compositional frame keeps transferred entry custody and its captured generation together" {
    const a = std.testing.allocator;
    const x = Property.lexicalRegion(0);
    const y = Property.lexicalRegion(1);
    const ports = [_]Property{
        .{ .region = x, .kind = .generation },          .{ .region = x, .kind = .backing_valid },
        .{ .region = x, .kind = .authority },           .{ .region = x, .kind = .read_authority },
        .{ .region = y, .kind = .generation },          .{ .region = y, .kind = .backing_valid },
        .{ .region = y, .kind = .authority },           .{ .region = y, .kind = .read_authority },
        .{ .region = 0, .kind = .value_custody },       .{ .region = 1, .kind = .value_custody },
        .{ .region = 2, .kind = .value_custody },       .{ .region = 3, .kind = .reference_origin },
        .{ .region = 3, .kind = .generation_snapshot }, .{ .region = 3, .kind = .backing_valid },
    };
    var paths: [2]EffectSummary = undefined;
    var ready: usize = 0;
    defer for (paths[0..ready]) |*path| path.deinit(a);
    // Opposite creation orders. A generation in the right capture
    // must follow its match in the common roots, not its local number.
    for ([_]u32{ x, y }, 0..) |source, i| {
        var stream: elementary.Instruction.Cursor = .{ .remaining = &.{
            .{ .operation = .{ .open_lexical_storage = .{ .region = source, .writable = true } } },
            .{ .operation = .{ .open_lexical_storage = .{ .region = if (i == 0) y else x, .writable = true } } },
            .{ .operation = .{ .property = .{ .target = ports[10], .action = .clear_custody } } },
            .{ .operation = .{ .property = .{ .target = ports[10], .action = .move_linear, .source = ports[8 + i] } }, .diagnostic = @enumFromInt(0) },
            .{ .operation = .{ .observe = .{ .source = .current(source), .destination = 3 } } },
        } };
        paths[i] = try EffectSummary.publishInstructions(a, &ports, &stream);
        ready += 1;
    }
    const Choice = EffectSummary.ValueChoice;
    var joint = (try Choice.merge(a, &paths[0], &paths[1], 8, null)).?;
    defer joint.deinit(a);
    try std.testing.expect(joint.has_draws);
    const expired: DiagnosticId = @enumFromInt(2);
    for (&paths, 0..) |*path, i| {
        var branch = try joint.nodes.items[@intFromEnum(joint.outputs.items[8])].draw.bind(a, &joint, i);
        defer branch.deinit(a);
        try std.testing.expect(try path.sameEffect(a, &branch));
        var read = try branch.thenInstructions(a, &.{
            .{ .operation = .{ .property = .{ .target = ports[0], .action = .fresh } } },
            .{ .operation = .{ .access_observation = .{ .source = .stored(3), .use = .{ .observe = .{ .backing = @enumFromInt(1), .temporal = expired } } } } },
        });
        defer read.deinit(a);
        try std.testing.expectEqual(i == 1, read.has_normal_exit);
        if (i == 0) try std.testing.expectEqual(expired, read.checks.items[read.checks.items.len - 1].origin.?);
    }
}

test "compositional frame forgets only the last copy of an unused register" {
    const allocator = std.testing.allocator;
    const a = Property.lexicalRegion(0);
    const b = Property.lexicalRegion(1);
    const ports = [_]Property{
        .{ .region = 0, .kind = .reference_origin },
        .{ .region = 0, .kind = .generation_snapshot },
        .{ .region = 0, .kind = .backing_valid },
        .{ .region = 1, .kind = .reference_origin },
        .{ .region = 1, .kind = .generation_snapshot },
        .{ .region = 1, .kind = .backing_valid },
    } ++ make: {
        var cells: [8]Property = undefined;
        for ([_]u32{ a, b }, 0..) |region, i| {
            for ([_]Property.Kind{ .generation, .authority, .read_authority, .backing_valid }, 0..) |kind, j|
                cells[i * 4 + j] = .{ .region = region, .kind = kind };
        }
        break :make cells;
    };
    const Edge = EffectSummary.FlowEdge;
    const open = [_]Edge{.{ .target = 1, .accesses = &.{
        .{ .operation = .{ .open_lexical_storage = .{ .region = a, .writable = true } } },
        .{ .operation = .{ .open_lexical_storage = .{ .region = b, .writable = true } } },
    } }};
    const select = [_]Edge{
        .{ .target = 2, .accesses = &.{.{ .operation = .{ .observe = .{ .source = .current(a), .destination = 1 } } }} },
        .{ .target = 2, .accesses = &.{.{ .operation = .{ .observe = .{ .source = .current(b), .destination = 1 } } }} },
    };
    const unused = [_][]const Edge{ &open, &select, &.{} };
    var raw = try EffectSummary.closeFlow(allocator, &ports, &unused, 0, 2);
    defer raw.deinit(allocator);
    try std.testing.expectEqual(2, raw.effects.items.len);
    var cut = try EffectSummary.closeFrame(allocator, &ports, 3, &unused, 0, 2);
    defer cut.deinit(allocator);
    try std.testing.expectEqual(1, cut.effects.items.len);
    for (cut.effects.items[0].nodes.items) |node| try std.testing.expect(node != .storage_identity);

    // One edge with a published effect reads the register after the join.
    // The exported snapshot must distinguish the two paths after renewal.
    const expired: DiagnosticId = @enumFromInt(17);
    var stream: elementary.Instruction.Cursor = .{ .remaining = &.{
        .{ .operation = .{ .observe = .{ .source = .stored(1), .destination = 0 } } },
        .{ .operation = .{ .property = .{ .target = .{ .region = a, .kind = .generation }, .action = .fresh } } },
    } };
    var save = try EffectSummary.publishInstructions(allocator, &ports, &stream);
    defer save.deinit(allocator);
    const used = [_][]const Edge{ &open, &select, &.{.{ .target = 3, .effect = &save }}, &.{} };
    var copied = try EffectSummary.closeFrame(allocator, &ports, 3, &used, 0, 3);
    defer copied.deinit(allocator);
    try std.testing.expectEqual(1, copied.effects.items.len);
    const returned = &copied.effects.items[0];
    try std.testing.expect(returned.has_draws);
    const caller = [_][]const Edge{
        &.{.{ .target = 1, .effect = returned }},
        &.{.{ .target = 2, .accesses = &.{.{ .operation = .{ .access_observation = .{
            .source = .stored(0),
            .use = .{ .observe = .{ .backing = @enumFromInt(16), .temporal = expired } },
        } } }} }},
        &.{},
    };
    var reads = try EffectSummary.closeFlow(allocator, &ports, &caller, 0, 2);
    defer reads.deinit(allocator);
    try std.testing.expectEqual(2, reads.effects.items.len);
    var failures: usize = 0;
    for (reads.effects.items) |*read| {
        if (!read.has_normal_exit) {
            try std.testing.expectEqual(expired, read.checks.getLast().origin.?);
            failures += 1;
        }
    }
    try std.testing.expectEqual(1, failures);
}

test "compositional frame renames private storage with its custody and observations only after last named use" {
    const allocator = std.testing.allocator;
    const diagnostic: DiagnosticId = @enumFromInt(42);
    const receipt: Property = .{ .region = 1, .kind = .acquisition_receipt };
    const regions = [_]u32{ Property.lexicalRegion(0), Property.lexicalRegion(1) };
    const kinds = [_]Property.Kind{ .custody, .acquisition_origin, .generation, .backing_valid, .occupancy, .read_authority, .authority };
    var ports: [4 + regions.len * kinds.len]Property = undefined;
    ports[0..4].* = .{
        .{ .region = 0, .kind = .reference_origin },
        .{ .region = 0, .kind = .generation_snapshot },
        .{ .region = 0, .kind = .backing_valid },
        receipt,
    };
    var init: [ports.len - 4 + 2]elementary.Instruction = undefined;
    init[0] = .{ .operation = .{ .property = .{ .target = receipt, .action = .clear_receipt } } };
    init[1] = .{ .operation = .{ .property = .{ .target = receipt, .action = .fresh } }, .diagnostic = diagnostic };
    const Edge = EffectSummary.FlowEdge;
    var paths: [2][2]elementary.Instruction = undefined;
    var select: [2]Edge = undefined;
    for (regions, 0..) |region, i| {
        for (kinds, 0..) |kind, j| {
            const offset = i * kinds.len + j;
            ports[4 + offset] = .{ .region = region, .kind = kind };
            init[2 + offset] = .{ .operation = .{ .property = .{
                .target = ports[4 + offset],
                .action = switch (kind) {
                    .generation => .fresh,
                    .custody => .clear_custody,
                    .acquisition_origin => .clear_receipt,
                    else => .{ .set = false },
                },
            } } };
        }
        paths[i] = .{
            .{ .operation = .{ .establish_storage = .{ .receipt = receipt, .region = region, .vacant = diagnostic } }, .diagnostic = diagnostic },
            .{ .operation = .{ .observe = .{ .source = .current(region), .destination = 0 } }, .diagnostic = diagnostic },
        };
        select[i] = .{ .target = 2, .accesses = &paths[i] };
    }
    const start = [_]Edge{.{ .target = 1, .accesses = &init }};
    const flow = [_][]const Edge{ &start, &select, &.{} };
    var cut = try EffectSummary.closeFrame(allocator, &ports, 3, &flow, 0, 2);
    defer cut.deinit(allocator);
    try std.testing.expectEqual(1, cut.effects.items.len);
    const live = &cut.effects.items[0];
    try std.testing.expect((try live.exitExposesBacking(allocator, 4, 0)).?);
    try std.testing.expect(try live.exitProvesVacantCustody(allocator, 4 + kinds.len, null));
    const retire: elementary.Instruction = .{ .operation = .{ .retire_storage = regions[0] }, .diagnostic = diagnostic };
    const use: elementary.Instruction = .{ .operation = .{ .access_observation = .{
        .source = .stored(0),
        .use = .{ .observe = .{ .backing = diagnostic, .temporal = diagnostic } },
    } } };
    var ok = try live.thenInstructions(allocator, &.{use});
    defer ok.deinit(allocator);
    try std.testing.expect(ok.has_normal_exit);
    var stale = try live.thenInstructions(allocator, &.{ retire, use });
    defer stale.deinit(allocator);
    try std.testing.expect(!stale.has_normal_exit);

    // A continuation that still names a particular site distinguishes them.
    const named = [_][]const Edge{ &start, &select, &.{.{ .target = 3, .accesses = &.{retire} }}, &.{} };
    var result = try EffectSummary.closeFrame(allocator, &ports, 3, &named, 0, 3);
    defer result.deinit(allocator);
    try std.testing.expectEqual(2, result.effects.items.len);
    try std.testing.expect(result.effects.items[0].has_normal_exit != result.effects.items[1].has_normal_exit);
}

test "compositional repeated acquisition requires disposal even after ending validity" {
    const allocator = std.testing.allocator;
    const storage = Property.lexicalRegion(0);
    const receipt: Property = .{ .region = 1, .kind = .acquisition_receipt };
    const outcome: Property = .{ .region = 1, .kind = .local_control };
    const recent: Property = .{ .region = storage, .kind = .custody };
    const backing: Property = .{ .region = storage, .kind = .backing_valid };
    const occupancy: Property = .{ .region = storage, .kind = .occupancy };
    const ports = [_]Property{
        receipt,                                     outcome,                                    recent,                                          backing,                                             occupancy,
        .{ .region = storage, .kind = .generation }, .{ .region = storage, .kind = .authority }, .{ .region = storage, .kind = .read_authority }, .{ .region = storage, .kind = .acquisition_origin },
    };
    var initial_stream: elementary.Instruction.Cursor = .{ .remaining = &.{
        .{ .operation = .{ .property = .{ .target = receipt, .action = .clear_receipt } } },
        .{ .operation = .{ .property = .{ .target = recent, .action = .clear_custody } } },
        .{ .operation = .{ .property = .{ .target = backing, .action = .{ .set = false } } } },
        .{ .operation = .{ .property = .{ .target = occupancy, .action = .{ .set = false } } } },
    } };
    var initial = try EffectSummary.publishInstructions(allocator, &ports, &initial_stream);
    defer initial.deinit(allocator);
    const diagnostic: DiagnosticId = @enumFromInt(0);
    var acquisitions = try initial.acquireOnInterface(allocator, outcome, receipt, diagnostic);
    defer for (&acquisitions) |*acquisition| acquisition.deinit(allocator);
    const establish = [_]elementary.Instruction{
        .{ .operation = .{ .establish_storage = .{ .receipt = receipt, .region = storage, .vacant = diagnostic } }, .diagnostic = diagnostic },
        .{ .operation = .{ .end_storage_lifetime = .{ .region = storage } }, .diagnostic = diagnostic },
    };
    var establishment_stream: elementary.Instruction.Cursor = .{ .remaining = &establish };
    var established = try initial.publishOnInterface(allocator, &establishment_stream);
    defer established.deinit(allocator);
    var success = try acquisitions[1].then(allocator, &established);
    defer success.deinit(allocator);
    var outstanding = try initial.then(allocator, &success);
    defer outstanding.deinit(allocator);
    const hidden: [ports.len]u32 = @splat(EffectSummary.discarded_result);
    try std.testing.expectError(error.OutstandingCustody, outstanding.checkLocalProjection(allocator, 0, &hidden, .{}));
    var reuse = try outstanding.then(allocator, &success);
    defer reuse.deinit(allocator);
    try std.testing.expect(!reuse.has_normal_exit);
    try std.testing.expectEqual(diagnostic, reuse.checks.items[reuse.checks.items.len - 1].origin.?);

    const dispose = [_]elementary.Instruction{
        .{ .operation = .{ .retire_storage = storage }, .diagnostic = diagnostic },
    };
    const transfer = [_]EffectSummary.FlowEdge{.{ .target = 1, .accesses = &dispose }};
    const entry = [_]EffectSummary.FlowEdge{.{ .target = 1, .effect = &initial }};
    const loop = [_]EffectSummary.FlowEdge{
        .{ .target = 2, .effect = &success },
        .{ .target = 3, .effect = &acquisitions[0] },
    };
    var closed = try EffectSummary.closeFlow(allocator, &ports, &.{ &entry, &loop, &transfer, &.{} }, 0, 3);
    defer closed.deinit(allocator);
    try std.testing.expect(closed.effects.items.len > 0);
    for (closed.effects.items) |*effect| {
        try std.testing.expect(effect.has_normal_exit);
        try std.testing.expectEqual(@as(usize, 0), effect.checks.items.len);
        var live = try effect.checkLocalProjection(allocator, 0, &hidden, .{});
        live.deinit(allocator);
    }
}

test "compositional conditional storage writes reach a projected alias after substitution" {
    const allocator = std.testing.allocator;
    const ports = [_]Property{
        .{ .region = 0, .kind = .generation },
        .{ .region = 1, .kind = .generation },
        .{ .region = Property.fieldRegion(4, true), .kind = .value_generation },
        .{ .region = 0, .kind = .custody },
        .{ .region = 1, .kind = .custody },
        .{ .region = Property.fieldRegion(4, true), .kind = .value_custody },
        .{ .region = 2, .kind = .reference_origin },
        .{ .region = 3, .kind = .control },
    };
    var builder = try EffectSummary.Builder.init(allocator, &ports, null);
    errdefer builder.effect.deinit(allocator);
    defer builder.deinitScratch(allocator);
    const select = try builder.intern(allocator, .{ .select = .{
        .read = 7,
        .write = 7,
        .control = true,
        .value = try builder.intern(allocator, .{ .storage_identity = 0 }),
        .fallback = try builder.intern(allocator, .{ .storage_identity = 1 }),
    } });
    for (0..ports.len) |i| try builder.appendOutput(allocator, if (i == 6) select else try builder.intern(allocator, .{ .input = @intCast(i) }));
    var caller = try builder.seal(allocator);
    builder.effect = .{};
    defer caller.deinit(allocator);

    var stream: elementary.Instruction.Cursor = .{ .remaining = &.{
        .{ .operation = .{ .property = .{ .target = ports[0], .action = .fresh } } },
        .{ .operation = .{ .property = .{ .target = ports[3], .action = .clear_custody } } },
    } };
    var renew = try EffectSummary.publishInstructions(allocator, &.{ ports[0], ports[3] }, &stream);
    defer renew.deinit(allocator);
    const call: EffectSummary.CallTransition = .{
        .coordinates = &.{ EffectSummary.discarded_result, EffectSummary.discarded_result },
        .origins = &.{ .{ .origin = ports[6] }, .{ .origin = ports[6] } },
        .input_count = 2,
    };
    var result = try call.apply(allocator, &caller, &renew);
    defer result.deinit(allocator);
    for ([_][3]u32{ .{ 0, 1, 2 }, .{ 0, 1, 0 }, .{ 0, 1, 1 }, .{ 0, 0, 2 }, .{ 0, 0, 0 } }) |names| {
        for ([_]bool{ false, true }) |left| {
            const map = names ++ names ++ [_]u32{ 3, 4 };
            var input: [ports.len]EffectSummary.Value = undefined;
            for (0..3) |i| input[i] = .{ .generation = .{ .invocation = 0, .name = map[i] } };
            for (3..6) |i| input[i] = .{ .custody = map[i] };
            input[6] = .absent_observation;
            input[7] = .{ .boolean = left };
            var output: [ports.len]EffectSummary.Value = undefined;
            try std.testing.expectEqualDeep(EffectSummary.Outcome.normal, try result.executeChecked(allocator, &map, &input, &output, 1));
            const chosen = if (left) names[0] else names[1];
            for (0..3) |i| {
                if (map[i] == chosen) {
                    try std.testing.expectEqual(1, output[i].generation.invocation);
                    try std.testing.expectEqualDeep(output[@intFromBool(!left)], output[i]);
                    try std.testing.expect(output[3 + i].custody == null);
                } else {
                    try std.testing.expectEqualDeep(input[i], output[i]);
                    try std.testing.expectEqualDeep(input[3 + i], output[3 + i]);
                }
            }
        }
    }
}

test "compositional storage binds alias predicates across correlated selections" {
    const allocator = std.testing.allocator;
    const left: Property = .{ .region = 0, .kind = .reference_origin };
    const right: Property = .{ .region = 1, .kind = .reference_origin };
    const first: Property = .{ .region = 2, .kind = .reference_origin };
    const second: Property = .{ .region = 3, .kind = .reference_origin };
    const caller_ports = [_]Property{
        left,                                            right,                                            first,                              second,
        .{ .region = left.region, .kind = .generation }, .{ .region = right.region, .kind = .generation }, .{ .region = 4, .kind = .control }, .{ .region = 5, .kind = .control },
    };
    var caller_builder = try EffectSummary.Builder.init(allocator, &caller_ports, null);
    errdefer caller_builder.effect.deinit(allocator);
    defer caller_builder.deinitScratch(allocator);
    const a = try caller_builder.intern(allocator, .{ .storage_identity = 0 });
    const b = try caller_builder.intern(allocator, .{ .storage_identity = 1 });
    const select_a = try caller_builder.intern(allocator, .{ .select = .{
        .read = 6,
        .write = 6,
        .control = true,
        .value = a,
        .fallback = b,
    } });
    const select_b = try caller_builder.intern(allocator, .{ .select = .{
        .read = 7,
        .write = 7,
        .control = true,
        .value = a,
        .fallback = b,
    } });
    for (&caller_ports, 0..) |property, port| {
        const value = if (std.meta.eql(property, first))
            select_a
        else if (std.meta.eql(property, second))
            select_b
        else
            try caller_builder.intern(allocator, .{ .input = @intCast(port) });
        try caller_builder.appendOutput(allocator, value);
    }
    var caller = try caller_builder.seal(allocator);
    caller_builder.effect = .{};
    defer caller.deinit(allocator);

    var callee_builder = try EffectSummary.Builder.init(allocator, &.{ left, right }, null);
    errdefer callee_builder.effect.deinit(allocator);
    defer callee_builder.deinitScratch(allocator);
    const alias = try callee_builder.intern(allocator, .{ .select = .{
        .read = 0,
        .write = 1,
        .value = .yes,
        .fallback = .no,
    } });
    try callee_builder.appendCheck(allocator, .{ .operand = alias, .expected = false, .origin = @enumFromInt(17) });
    for (0..2) |port| {
        const value = try callee_builder.intern(allocator, .{ .input = @intCast(port) });
        try callee_builder.appendOutput(allocator, value);
    }
    var callee = try callee_builder.seal(allocator);
    callee_builder.effect = .{};
    defer callee.deinit(allocator);

    for ([_]?Property{ null, first, second }) |other| {
        const call: EffectSummary.CallTransition = .{
            .coordinates = &.{ EffectSummary.discarded_result, 1 },
            .origins = &.{ .{ .origin = first }, if (other) |p| .{ .origin = p } else null },
            .input_count = 2,
        };
        var result = try call.apply(allocator, &caller, &callee);
        defer result.deinit(allocator);
        try std.testing.expectEqual(@as(usize, 1), result.checks.items.len);
        for (0..8) |combination| {
            const flag_a = combination & 1 != 0;
            const flag_b = combination & 2 != 0;
            const aliases = combination & 4 != 0;
            const right_storage: u32 = if (aliases) 0 else 1;
            const mapping = [_]u32{ 0, right_storage, 2, 3, 0, right_storage, 6, 7 };
            const input = [_]bool{ false, false, false, false, false, false, flag_a, flag_b };
            const expected = aliases or (if (other) |selected| flag_a == (if (std.meta.eql(selected, first)) flag_a else flag_b) else !flag_a);
            const check = result.checks.items[0];
            try std.testing.expectEqual(expected, result.evaluate(check.operand, &mapping, &input) != check.expected);
        }
    }
}

test "compositional storage publication checks separation from selected inputs" {
    const allocator = std.testing.allocator;
    const receipt: Property = .{ .region = 2, .kind = .acquisition_receipt };
    const selected: Property = .{ .region = 3, .kind = .reference_origin };
    const result = [_]Property{
        .{ .region = 1, .kind = .reference_origin },
        .{ .region = 1, .kind = .generation },
        .{ .region = 1, .kind = .acquisition_origin },
        .{ .region = 1, .kind = .backing_valid },
        .{ .region = 1, .kind = .occupancy },
        .{ .region = 1, .kind = .authority },
        .{ .region = 1, .kind = .read_authority },
        .{ .region = 1, .kind = .custody },
    };
    const callee_ports = [_]Property{ receipt, selected } ++ result;
    const caller_ports = callee_ports ++ [_]Property{
        .{ .region = 0, .kind = .reference_origin },
        .{ .region = 0, .kind = .generation },
        .{ .region = 4, .kind = .control },
    };
    const diagnostic: DiagnosticId = @enumFromInt(17);
    const vacancy: DiagnosticId = @enumFromInt(18);
    var instructions: elementary.Instruction.Cursor = .{ .remaining = &.{.{
        .operation = .{ .establish_storage = .{ .receipt = receipt, .region = 1, .vacant = vacancy } },
        .diagnostic = diagnostic,
    }} };
    var callee = try EffectSummary.publishInstructions(allocator, &callee_ports, &instructions);
    defer callee.deinit(allocator);
    const caller = caller: {
        var builder = try EffectSummary.Builder.init(allocator, &caller_ports, null);
        errdefer builder.effect.deinit(allocator);
        defer builder.deinitScratch(allocator);
        const inside = try builder.intern(allocator, .{ .storage_identity = 2 });
        const outside = try builder.intern(allocator, .{ .storage_identity = 10 });
        const choice = try builder.intern(allocator, .{ .select = .{
            .read = 12,
            .write = 12,
            .control = true,
            .value = inside,
            .fallback = outside,
        } });
        for (0..caller_ports.len) |port| {
            const value = if (port == 1) choice else try builder.intern(allocator, .{ .input = @intCast(port) });
            try builder.appendOutput(allocator, value);
        }
        break :caller try builder.seal(allocator);
    };
    var reaching = caller;
    defer reaching.deinit(allocator);
    const call: EffectSummary.CallTransition = .{
        .coordinates = &.{ 0, EffectSummary.discarded_result, 2, 3, 4, 5, 6, 7, 8, 9 },
        .origins = &.{ null, .{ .origin = selected } },
        .input_count = 2,
        .result_vacancy = vacancy,
    };
    var publication = try call.apply(allocator, &reaching, &callee);
    defer publication.deinit(allocator);
    const gen: EffectSummary.Value = .{ .generation = .{ .invocation = 0, .name = 1 } };
    var input = [_]EffectSummary.Value{
        .{ .acquisition_receipt = .{ .invocation = 0, .name = 0 } },
        .absent_observation,
        .absent_observation,
        gen,
        .absent_receipt,
        .{ .boolean = false },
        .{ .boolean = false },
        .{ .boolean = false },
        .{ .boolean = false },
        .{ .custody = null },
        .{ .reference_origin = 0 },
        gen,
        .{ .boolean = false },
    };
    const mapping = [_]u32{ 2, 3, 1, 1, 1, 1, 1, 1, 1, 1, 0, 0, 4 };
    var output: [caller_ports.len]EffectSummary.Value = undefined;
    try std.testing.expectEqual(.normal, try publication.executeChecked(allocator, &mapping, &input, &output, 1));
    try std.testing.expectEqualDeep(input[0], output[4]);
    input[12] = .{ .boolean = true };
    try std.testing.expectEqualDeep(EffectSummary.Outcome{ .failure = vacancy }, try publication.executeChecked(allocator, &mapping, &input, &output, 1));
}

test "compositional storage scope exit closes access before lexical reuse" {
    const allocator = std.testing.allocator;
    const lexical = Property.lexicalRegion(1);
    const ports = [_]Property{
        .{ .region = lexical, .kind = .reference_origin },
        .{ .region = lexical, .kind = .generation },
        .{ .region = lexical, .kind = .backing_valid },
        .{ .region = lexical, .kind = .authority },
        .{ .region = lexical, .kind = .read_authority },
        .{ .region = lexical, .kind = .occupancy },
        .{ .region = 0, .kind = .reference_origin },
        .{ .region = 0, .kind = .generation_snapshot },
        .{ .region = 0, .kind = .backing_valid },
    };
    const inactive: DiagnosticId = @enumFromInt(17);
    const expired: DiagnosticId = @enumFromInt(18);
    const open: elementary.Instruction = .{ .operation = .{ .open_lexical_storage = .{ .region = lexical, .writable = false } } };
    const close: elementary.Instruction = .{ .operation = .{ .end_storage_lifetime = .{ .region = lexical, .cause = .scope } } };
    var stream: elementary.Instruction.Cursor = .{ .remaining = &.{
        open,
        .{ .operation = .{ .observe = .{ .source = .current(lexical), .destination = 0 } }, .diagnostic = inactive },
        close,
    } };
    var closed = try EffectSummary.publishInstructions(allocator, &ports, &stream);
    defer closed.deinit(allocator);
    const observe: elementary.Instruction = .{ .operation = .{ .access_observation = .{
        .source = .stored(ports[6].region),
        .use = .{ .observe = .{ .backing = inactive, .temporal = expired } },
    } } };
    var inactive_use = try closed.thenInstructions(allocator, &.{observe});
    defer inactive_use.deinit(allocator);
    var renewed_use = try closed.thenInstructions(allocator, &.{ open, observe });
    defer renewed_use.deinit(allocator);
    const initial: EffectSummary.Value = .{ .generation = .{ .invocation = 0, .name = 0 } };
    const input = [_]EffectSummary.Value{
        .absent_observation,   initial,              .{ .boolean = false }, .{ .boolean = false },
        .{ .boolean = false }, .{ .boolean = true }, .absent_observation,   .absent_observation,
        .{ .boolean = false },
    };
    const mapping = [_]u32{ 1, 1, 1, 1, 1, 1, 0, 0, 0 };
    var output: [ports.len]EffectSummary.Value = undefined;
    try std.testing.expectEqual(.normal, try closed.executeChecked(allocator, &mapping, &input, &output, 1));
    try std.testing.expect(!output[2].boolean and !output[3].boolean and !output[4].boolean);
    try std.testing.expect(output[5].boolean);
    try std.testing.expectEqualDeep(output[1], output[7]);
    try std.testing.expectEqualDeep(EffectSummary.Outcome{ .failure = inactive }, try inactive_use.executeChecked(allocator, &mapping, &input, &output, 1));
    try std.testing.expectEqualDeep(EffectSummary.Outcome{ .failure = expired }, try renewed_use.executeChecked(allocator, &mapping, &input, &output, 1));
}

test "compositional backing follows conditional parent snapshots without joining generations" {
    const a = std.testing.allocator;
    const ports = [_]Property{
        .{ .region = 0, .kind = .control },
        .{ .region = 1, .kind = .reference_origin },
        .{ .region = 1, .kind = .generation_snapshot },
        .{ .region = 2, .kind = .generation },
        .{ .region = 2, .kind = .backing_valid },
        .{ .region = 2, .kind = .acquisition_origin },
        .{ .region = 4, .kind = .generation_snapshot },
        .{ .region = 3, .kind = .generation },
        .{ .region = 3, .kind = .backing_valid },
        .{ .region = 3, .kind = .acquisition_origin },
        .{ .region = 5, .kind = .generation_snapshot },
        .{ .region = 4, .kind = .generation },
        .{ .region = 4, .kind = .backing_valid },
        .{ .region = 5, .kind = .generation },
        .{ .region = 5, .kind = .backing_valid },
        .{ .region = 6, .kind = .generation },
        .{ .region = 6, .kind = .backing_valid },
    };
    var builder = try EffectSummary.Builder.init(a, &ports, null);
    defer builder.deinitScratch(a);
    var prefix = build: {
        errdefer builder.effect.deinit(a);
        for (0..ports.len) |i| {
            const node: EffectSummary.Node = switch (i) {
                1, 2 => .{
                    .select = .{
                        .control = true,
                        .read = 0,
                        .write = 0,
                        // The two addresses have separate bounds. The choice
                        // selects the target and its own snapshot together.
                        .value = try builder.intern(a, .{ .restricted = .{
                            try builder.intern(a, if (i == 1) .{ .storage_identity = 3 } else .{ .input = 3 }),
                            try builder.intern(a, if (i == 1) .{ .storage_identity = 11 } else .{ .input = 6 }),
                        } }),
                        .fallback = try builder.intern(a, .{ .restricted = .{
                            try builder.intern(a, if (i == 1) .{ .storage_identity = 7 } else .{ .input = 7 }),
                            try builder.intern(a, if (i == 1) .{ .storage_identity = 13 } else .{ .input = 10 }),
                        } }),
                    },
                },
                else => .{ .input = @intCast(i) },
            };
            const branch = try builder.intern(a, node);
            // Bound the selection after joining the two addresses.
            try builder.appendOutput(a, if (i == 1 or i == 2) try builder.intern(a, .{ .restricted = .{
                branch,
                try builder.intern(a, if (i == 1) .{ .storage_identity = 15 } else .{ .input = 15 }),
            } }) else branch);
        }
        break :build try builder.seal(a);
    };
    defer prefix.deinit(a);
    const stale: DiagnosticId = @enumFromInt(1);
    const dead: DiagnosticId = @enumFromInt(2);
    var effect = try prefix.thenInstructions(a, &.{.{ .operation = .{ .access_observation = .{
        .checked_inputs = &.{},
        .source = .stored(ports[1].region),
        .use = .{ .observe = .{ .backing = dead, .temporal = stale } },
    } } }});
    defer effect.deinit(a);
    var mapping: [ports.len]u32 = undefined;
    var input: [ports.len]EffectSummary.Value = undefined;
    var output: [ports.len]EffectSummary.Value = undefined;
    for (ports, 0..) |port, i| {
        mapping[i] = port.region;
        input[i] = switch (port.kind) {
            .generation => .{ .generation = .{ .invocation = 0, .name = i } },
            .generation_snapshot, .reference_origin => .absent_observation,
            .acquisition_origin => .{ .acquisition_receipt = .{ .invocation = 0, .name = i } },
            else => .{ .boolean = true },
        };
    }
    for (0..256) |bits| {
        const first = bits & 1 != 0;
        input[0].boolean = first;
        input[6] = if (bits & 2 == 0) input[11] else input[13];
        input[10] = if (bits & 4 == 0) input[13] else input[11];
        input[12].boolean = bits & 8 == 0;
        input[14].boolean = bits & 16 == 0;
        input[4].boolean = bits & 32 == 0;
        input[8].boolean = bits & 64 == 0;
        input[16].boolean = bits & 128 == 0;
        const live = if (first) input[4].boolean and input[12].boolean else input[8].boolean and input[14].boolean;
        const current = if (first) bits & 2 == 0 else bits & 4 == 0;
        const expected: EffectSummary.Outcome = if (!live or !input[16].boolean) .{ .failure = dead } else if (!current) .{ .failure = stale } else .normal;
        try std.testing.expectEqualDeep(expected, try effect.executeChecked(a, &mapping, &input, &output, 1));
    }
}

test "compositional subplace dependencies survive rebinding but prove no element identity" {
    const a = std.testing.allocator;
    const ports = [_]Property{
        .{ .region = 0, .kind = .reference_origin }, .{ .region = 0, .kind = .generation_snapshot },
        .{ .region = 1, .kind = .reference_origin }, .{ .region = 1, .kind = .generation_snapshot },
        .{ .region = 0, .kind = .backing_valid },    .{ .region = 1, .kind = .backing_valid },
    };
    var stream: elementary.Instruction.Cursor = .{ .remaining = &.{
        .{ .operation = .{ .observe = .{ .source = .stored(0), .destination = 1, .mode = .{ .select_slot = .stored(1) } } }, .diagnostic = @enumFromInt(0) },
    } };
    var derived = try EffectSummary.publishInstructions(a, &ports, &stream);
    defer derived.deinit(a);
    var widened = try std.DynamicBitSetUnmanaged.initEmpty(a, 2);
    defer widened.deinit(a);
    for (0..2) |index| {
        widened.set(index);
        try std.testing.expect(try derived.exportsAnyInput(a, &widened));
        widened.unset(index);
    }
    var rebound = try derived.rebind(a, &ports, &.{ 2, 3, 0, 1, 5, 4 });
    defer rebound.deinit(a);
    for (0..2) |i| {
        const node = rebound.nodes.items[@intFromEnum(rebound.outputs.items[i])];
        try std.testing.expectEqual(i + 2, rebound.nodes.items[@intFromEnum(node.dependent.parts[0])].input);
        try std.testing.expectEqual(i, rebound.nodes.items[@intFromEnum(node.dependent.parts[1])].input);
    }
    try std.testing.expect(try rebound.selectedStorage(a, ports[0], .contents) == null);
    var compare: elementary.Instruction.Cursor = .{ .remaining = &.{
        .{ .operation = .{ .property = .{ .target = ports[1], .other = ports[3], .action = .{ .require_identity = true } } }, .diagnostic = @enumFromInt(0) },
    } };
    var check = try EffectSummary.publishInstructions(a, &ports, &compare);
    defer check.deinit(a);
    try std.testing.expectError(error.UnsupportedInheritedAccess, rebound.then(a, &check));
    const clear = [_]elementary.Instruction{
        .{ .operation = .{ .property = .{ .target = ports[0], .action = .clear_observation } } },
        .{ .operation = .{ .property = .{ .target = ports[1], .action = .clear_observation } } },
    };
    // A structural move transports the same pair as a copy followed
    // by vacating the source, including after caller substitution.
    const move: elementary.Instruction = .{ .operation = .{ .observe = .{
        .source = .stored(0),
        .destination = 1,
        .mode = .move,
    } } };
    var copy = move;
    copy.operation.observe.mode = .copy;
    var moved = try rebound.thenInstructions(a, &.{move});
    defer moved.deinit(a);
    var expected = try rebound.thenInstructions(a, &([_]elementary.Instruction{copy} ++ clear));
    defer expected.deinit(a);
    try std.testing.expect(try moved.sameEffect(a, &expected));
    for (0..2) |index| {
        try std.testing.expect(moved.exitIsAbsentObservation(index));
        try std.testing.expect(moved.nodes.items[@intFromEnum(moved.outputs.items[index + 2])] == .dependent);
    }
    var cleared = try rebound.thenInstructions(a, &clear);
    defer cleared.deinit(a);
    for (cleared.nodes.items) |node| try std.testing.expect(node != .dependent);
}

test "compositional lifetime support closes over paired observations and distinct renewals" {
    const a = std.testing.allocator;
    const dead: DiagnosticId = @enumFromInt(0);
    const stale: DiagnosticId = @enumFromInt(1);
    // Keep the saved version before its origin, with unrelated ports in between.
    const ports = [_]Property{
        .{ .region = 0, .kind = .generation },          .{ .region = 0, .kind = .backing_valid },
        .{ .region = 3, .kind = .generation_snapshot }, .{ .region = 1, .kind = .generation },
        .{ .region = 1, .kind = .backing_valid },       .{ .region = 1, .kind = .generation_snapshot },
        .{ .region = 2, .kind = .generation },          .{ .region = 2, .kind = .backing_valid },
        .{ .region = 3, .kind = .reference_origin },    .{ .region = 3, .kind = .backing_valid },
    };
    var identity = try EffectSummary.publishIdentity(a, &ports);
    defer identity.deinit(a);
    var initial = try identity.thenInstructions(a, &.{.{
        .operation = .{ .observe = .{ .source = .current(0), .destination = 3 } },
        .diagnostic = dead,
    }});
    defer initial.deinit(a);
    const access: elementary.Instruction = .{ .operation = .{ .access_observation = .{
        .source = .stored(ports[8].region),
        .use = .{ .observe = .{ .temporal = stale, .backing = dead } },
    } } };
    var bound: elementary.Instruction = .{ .operation = .{ .observe = .{
        .source = .stored(3),
        .destination = 3,
        .mode = .{ .restrict = .{ .region = 1, .observation = ports[5] } },
    } }, .diagnostic = dead };
    var other = bound;
    other.operation.observe.mode.restrict.region = 2;
    // A common snapshot does not imply a common place.
    var step = try identity.thenInstructions(a, &.{ bound, other, bound });
    defer step.deinit(a);
    const stable = [_]*const EffectSummary{ &identity, &step };
    try std.testing.expect(try EffectSummary.coversIterations(a, &.{&step}, &stable));
    var anchored = try initial.then(a, &step);
    defer anchored.deinit(a);
    var checked = try anchored.thenInstructions(a, &.{access});
    defer checked.deinit(a);
    const yes: EffectSummary.Value = .{ .boolean = true };
    const saved: EffectSummary.Value = .{ .generation = .{ .invocation = 0, .name = 1 } };
    const different: EffectSummary.Value = .{ .generation = .{ .invocation = 0, .name = 2 } };
    var output: [ports.len]EffectSummary.Value = undefined;
    for (0..32) |bits| {
        var input = [_]EffectSummary.Value{ different, yes, .absent_observation, saved, yes, saved, saved, yes, .absent_observation, yes };
        for ([_]usize{ 1, 4, 7 }, 0..) |port, i| input[port].boolean = bits & (@as(usize, 1) << @intCast(i)) == 0;
        if (bits & 8 != 0) input[3] = different;
        if (bits & 16 != 0) input[6] = different;
        const expected: EffectSummary.Outcome = if (bits == 0) .normal else .{ .failure = if (bits & 7 != 0) dead else stale };
        try std.testing.expectEqualDeep(expected, try checked.executeChecked(a, &.{ 0, 0, 3, 1, 1, 1, 2, 2, 3, 3 }, &input, &output, 1));
    }

    // One place can be observed at different fresh generations. The
    // incompatible pair makes later use impossible, but not carriage.
    bound.operation.observe.mode.restrict = .current(1);
    const renew: elementary.Instruction = .{ .operation = .{ .property = .{ .target = ports[3], .action = .fresh } } };
    var once = try identity.thenInstructions(a, &.{ renew, bound });
    defer once.deinit(a);
    var twice = try once.then(a, &once);
    defer twice.deinit(a);
    var thrice = try twice.then(a, &once);
    defer thrice.deinit(a);
    try std.testing.expect(!try EffectSummary.coversIterations(a, &.{&once}, &.{ &identity, &once }));
    try std.testing.expect(try EffectSummary.coversIterations(a, &.{&once}, &.{ &identity, &once, &twice, &thrice }));
    var carried = try initial.then(a, &thrice);
    defer carried.deinit(a);
    try std.testing.expect(carried.has_normal_exit);
    var invalid = try carried.thenInstructions(a, &.{access});
    defer invalid.deinit(a);
    try std.testing.expect(!invalid.has_normal_exit);
}

test "compositional opaque slot access retains independent snapshots and backing authority" {
    const a = std.testing.allocator;
    const ports = [_]Property{
        .{ .region = 0, .kind = .generation },          .{ .region = 0, .kind = .generation_snapshot },
        .{ .region = 0, .kind = .backing_valid },       .{ .region = 0, .kind = .authority },
        .{ .region = 0, .kind = .read_authority },      .{ .region = 1, .kind = .generation },
        .{ .region = 1, .kind = .generation_snapshot }, .{ .region = 1, .kind = .backing_valid },
        .{ .region = 2, .kind = .reference_origin },    .{ .region = 2, .kind = .generation_snapshot },
        .{ .region = 3, .kind = .reference_origin },    .{ .region = 3, .kind = .generation_snapshot },
        .{ .region = 2, .kind = .backing_valid },       .{ .region = 3, .kind = .backing_valid },
        .{ .region = 4, .kind = .reference_origin },    .{ .region = 4, .kind = .generation_snapshot },
        .{ .region = 4, .kind = .backing_valid },       .{ .region = 5, .kind = .generation },
        .{ .region = 5, .kind = .generation_snapshot }, .{ .region = 5, .kind = .backing_valid },
        .{ .region = 6, .kind = .control },
    };
    const instructions = [_]elementary.Instruction{
        .{ .operation = .{ .observe = .{ .source = .{ .region = 0, .observation = ports[1] }, .destination = 2 } } },
        .{ .operation = .{ .observe = .{
            .source = .stored(2),
            .destination = 3,
            .mode = .{ .select_slot = .{ .region = 1, .observation = ports[6] } },
        } }, .diagnostic = @enumFromInt(1) },
    };
    var stream: elementary.Instruction.Cursor = .{ .remaining = &instructions };
    var selected = try EffectSummary.publishInstructions(a, &ports, &stream);
    defer selected.deinit(a);
    // Both forms must keep the formal's saved version, even if it is
    // already stale. Selecting directly cannot take a fresh snapshot.
    var direct = instructions;
    direct[1].operation.observe.source = direct[0].operation.observe.source;
    stream.remaining = &direct;
    var equivalent = try EffectSummary.publishInstructions(a, &ports, &stream);
    defer equivalent.deinit(a);
    try std.testing.expect(try equivalent.sameEffect(a, &selected));
    const stale: DiagnosticId = @enumFromInt(0);
    const dead: DiagnosticId = @enumFromInt(1);
    const denied: DiagnosticId = @enumFromInt(2);
    const consume: elementary.Instruction = .{ .operation = .{ .access_observation = .{
        .checked_inputs = &.{0},
        .source = .stored(ports[10].region),
        .use = .{ .read = .{
            .validation = .{ .backing = dead, .temporal = stale },
            .authority = denied,
            .write_authority = denied,
            .occupancy = null,
            .consume = .{ .slot = @enumFromInt(3) },
        } },
    } } };
    var checked = try selected.thenInstructions(a, &.{consume});
    defer checked.deinit(a);
    // Keep an alias in another bundle. Repeating the same derivation
    // creates a new selection even when both dependency pairs coincide.
    const save: elementary.Instruction = .{ .operation = .{ .observe = .{
        .source = .{ .region = 3, .bundle_region = 3, .observation = ports[11] },
        .destination = 4,
    } } };
    var aliased = try selected.thenInstructions(a, &.{save});
    defer aliased.deinit(a);
    // Saving a selection on just one arm does not make the original
    // register depend on the decision. Both registers are private.
    {
        const Choice = EffectSummary.ValueChoice;
        var joined = (try Choice.merge(a, &aliased, &selected, 10, null)).?;
        defer joined.deinit(a);
        for ([_]usize{ 10, 11 }) |port|
            try std.testing.expect(joined.nodes.items[@intFromEnum(joined.outputs.items[port])] == .dependent);
        for ([_]usize{ 14, 15 }) |port|
            try std.testing.expect(joined.nodes.items[@intFromEnum(joined.outputs.items[port])] == .draw);

        var index = try EffectSummary.indexPorts(a, &ports);
        defer index.deinit(a);
        var last = @as([ports.len]usize, @splat(0));
        const continuation = EffectSummary.Continuation{ .ports = &ports, .index = &index, .last = &last, .position = 1 };
        var cut = try continuation.forget(a, 10, &joined);
        defer cut.deinit(a);
        try std.testing.expect(!cut.has_draws);
        try std.testing.expect(cut.exitIsBooleanConstant(16, false));
        try std.testing.expect(cut.exitPreservesEntry(2));
    }
    var cleared = try aliased.thenInstructions(a, &.{consume});
    defer cleared.deinit(a);
    for ([_]usize{ 10, 11, 14, 15 }) |port| try std.testing.expect(cleared.exitIsAbsentObservation(port));
    for (cleared.nodes.items) |node| try std.testing.expect(node != .dependent);

    // Restricting a copy adds a lifetime bound. It cannot shield
    // either operand from consumption through a different alias.
    const restrict: elementary.Instruction = .{ .operation = .{ .observe = .{
        .source = .stored(4),
        .destination = 4,
        .mode = .{ .restrict = .{ .region = 1, .observation = ports[6] } },
    } }, .diagnostic = dead };
    var extra = restrict;
    extra.operation.observe.mode.restrict = .{ .region = 5, .observation = ports[18] };
    var bounded = try aliased.thenInstructions(a, &.{ extra, restrict });
    defer bounded.deinit(a);
    var exhausted = try bounded.thenInstructions(a, &.{consume});
    defer exhausted.deinit(a);
    for ([_]usize{ 10, 11, 14, 15 }) |port| try std.testing.expect(exhausted.exitIsAbsentObservation(port));
    for (exhausted.nodes.items) |node| try std.testing.expect(node != .dependent and node != .restricted);

    var borrow = restrict;
    borrow.operation.observe.mode = .{ .borrow = .{ .bound = restrict.operation.observe.mode.restrict } };
    var loan = try aliased.thenInstructions(a, &.{borrow});
    defer loan.deinit(a);
    var read = consume;
    read.operation.access_observation.source = .stored(ports[14].region);
    const request = &read.operation.access_observation.use.read;
    read.operation.access_observation.checked_inputs = null;
    request.consume = .none;
    request.occupancy = denied;
    try std.testing.expectError(error.UnsupportedInheritedAccess, loan.thenInstructions(a, &.{read}));
    request.write_authority = null;
    try std.testing.expectError(error.UnsupportedInheritedAccess, bounded.thenInstructions(a, &.{read}));
    var readable = try loan.thenInstructions(a, &.{read});
    defer readable.deinit(a);
    // Adding a temporal bound before the occupancy promise has the same
    // obligations as adding it afterwards. Neither order grants writes.
    var before = try aliased.thenInstructions(a, &.{ extra, borrow });
    defer before.deinit(a);
    var after = try loan.thenInstructions(a, &.{extra});
    defer after.deinit(a);
    var read_before = try before.thenInstructions(a, &.{read});
    defer read_before.deinit(a);
    var read_after = try after.thenInstructions(a, &.{read});
    defer read_after.deinit(a);
    var write = read;
    write.operation.access_observation.use.read.write_authority = denied;
    try std.testing.expectError(error.UnsupportedInheritedAccess, before.thenInstructions(a, &.{write}));
    try std.testing.expectError(error.UnsupportedInheritedAccess, after.thenInstructions(a, &.{write}));
    // Mutability allows using the backing's grant. The occupancy
    // promise itself neither authorizes a write nor hands over custody.
    var mutable = borrow;
    mutable.operation.observe.mode.borrow.writable = true;
    var writable = try aliased.thenInstructions(a, &.{mutable});
    defer writable.deinit(a);
    try std.testing.expect(!try loan.sameEffect(a, &writable));
    var writing = try writable.thenInstructions(a, &.{write});
    defer writing.deinit(a);
    var bounded_write = try writable.thenInstructions(a, &.{ extra, write });
    defer bounded_write.deinit(a);
    var retired = try loan.thenInstructions(a, &.{consume});
    defer retired.deinit(a);
    for ([_]usize{ 14, 15 }) |port| try std.testing.expect(retired.exitIsAbsentObservation(port));

    var reselected = try bounded.then(a, &selected);
    defer reselected.deinit(a);
    var kept = try reselected.thenInstructions(a, &.{consume});
    defer kept.deinit(a);
    for ([_]usize{ 14, 15 }) |port| {
        const node = kept.nodes.items[@intFromEnum(kept.outputs.items[port])];
        try std.testing.expect(node == .restricted);
        const inner = kept.nodes.items[@intFromEnum(node.restricted[0])];
        try std.testing.expect(inner == .restricted);
        try std.testing.expect(kept.nodes.items[@intFromEnum(inner.restricted[0])] == .dependent);
    }

    var independent = try aliased.then(a, &selected);
    defer independent.deinit(a);
    try std.testing.expect(!try aliased.sameEffect(a, &independent));
    var repeated = try independent.then(a, &selected);
    defer repeated.deinit(a);
    try std.testing.expect(try repeated.sameEffect(a, &independent));
    var remaining = try repeated.thenInstructions(a, &.{consume});
    defer remaining.deinit(a);
    var use_saved = consume;
    use_saved.operation.access_observation.source = .stored(ports[14].region);
    var through_bounds = try bounded.thenInstructions(a, &.{use_saved});
    defer through_bounds.deinit(a);
    for ([_]usize{ 10, 11, 14, 15 }) |port| try std.testing.expect(through_bounds.exitIsAbsentObservation(port));
    try std.testing.expectError(error.UnsupportedInheritedAccess, loan.thenInstructions(a, &.{use_saved}));
    try std.testing.expectError(error.UnsupportedInheritedAccess, writable.thenInstructions(a, &.{use_saved}));
    var emptied = try remaining.thenInstructions(a, &.{use_saved});
    defer emptied.deinit(a);
    try std.testing.expect(emptied.has_normal_exit);
    for (emptied.nodes.items) |node| try std.testing.expect(node != .dependent);

    // The active selection is public, only the saved copy differs.
    // Consuming the former rewrites the copy pointwise. It does
    // not force a decision that the instruction never observes.
    {
        var index = try EffectSummary.indexPorts(a, &ports);
        defer index.deinit(a);
        var paths: EffectSummary.Closure = .{};
        defer paths.deinit(a);
        try paths.effects.ensureTotalCapacity(a, 2);
        paths.effects.appendAssumeCapacity(aliased.share());
        paths.effects.appendAssumeCapacity(independent.share());
        const Choice = EffectSummary.ValueChoice;
        try Choice.factor(a, &paths, 14, &index);
        try std.testing.expectEqual(1, paths.effects.items.len);
        try std.testing.expect(paths.effects.items[0].has_draws);
        var consumed_group = try paths.effects.items[0].thenInstructions(a, &.{consume});
        defer consumed_group.deinit(a);
        try std.testing.expect(consumed_group.has_draws);
        for ([_]*const EffectSummary{ &aliased, &independent }, 0..) |original, i| {
            var used = try consumed_group.nodes.items[@intFromEnum(consumed_group.outputs.items[14])].draw.bind(a, &consumed_group, i);
            defer used.deinit(a);
            var expected = try original.thenInstructions(a, &.{consume});
            defer expected.deinit(a);
            try std.testing.expect(try used.sameEffect(a, &expected));
            try std.testing.expectEqual(i == 0, used.exitIsAbsentObservation(14));
            try std.testing.expectEqual(i == 0, used.exitIsAbsentObservation(15));
        }
    }

    // Only one arm reselects. Consuming the reaching handle must
    // spare the saved selection exactly on that arm.
    var merged_result = blk: {
        var branches: [2]EffectSummary = undefined;
        var initialized: usize = 0;
        defer for (branches[0..initialized]) |*arm| arm.deinit(a);
        for (&branches, [_]*const EffectSummary{ &aliased, &independent }, 0..) |*arm, base, index| {
            var block: InstructionList = .{};
            defer block.deinit(a);
            try block.emit(a, ports[20], .{ .require = index == 1 });
            var guard = try EffectSummary.publishBlock(a, &block, &ports, 0);
            defer guard.deinit(a);
            arm.* = try base.then(a, &guard);
            initialized += 1;
        }
        var merged = (try EffectSummary.Closure.factorPair(a, &branches[0], &branches[1], aliased.checks.items.len)).?;
        defer merged.deinit(a);
        var used = try merged.thenInstructions(a, &.{consume});
        defer used.deinit(a);
        for ([_]usize{ 10, 11 }) |port| try std.testing.expect(used.exitIsAbsentObservation(port));
        var result = try used.thenInstructions(a, &.{use_saved});
        errdefer result.deinit(a);
        try std.testing.expect(result.has_normal_exit);
        for (result.nodes.items) |node| try std.testing.expect(node != .dependent);
        try std.testing.expect(result.checks.items.len > used.checks.items.len);
        break :blk result;
    };
    defer merged_result.deinit(a);

    // Consume on one branch, then use a saved copy after the join.
    var arms: [2]EffectSummary = undefined;
    var count: usize = 0;
    defer for (arms[0..count]) |*arm| arm.deinit(a);
    for (&arms, [_]bool{ false, true }) |*arm, early| {
        var block: InstructionList = .{};
        defer block.deinit(a);
        try block.emit(a, ports[20], .{ .require = early });
        var guard = try EffectSummary.publishBlock(a, &block, &ports, 0);
        defer guard.deinit(a);
        var branch = try aliased.then(a, &guard);
        defer branch.deinit(a);
        arm.* = if (early) try branch.thenInstructions(a, &.{consume}) else branch.share();
        count += 1;
    }
    var late = try arms[0].thenInstructions(a, &.{use_saved});
    defer late.deinit(a);
    var twice = try arms[1].thenInstructions(a, &.{use_saved});
    defer twice.deinit(a);
    var joined = (try EffectSummary.Closure.factorPair(a, &arms[0], &arms[1], aliased.checks.items.len)).?;
    defer joined.deinit(a);
    var final = try joined.thenInstructions(a, &.{use_saved});
    defer final.deinit(a);
    for ([_]usize{ 10, 11, 14, 15 }) |port| try std.testing.expect(final.exitIsAbsentObservation(port));

    const backing: EffectSummary.Value = .{ .generation = .{ .invocation = 0, .name = 1 } };
    const anchor: EffectSummary.Value = .{ .generation = .{ .invocation = 0, .name = 2 } };
    const yes: EffectSummary.Value = .{ .boolean = true };
    const mapping = [_]u32{ 0, 0, 0, 0, 0, 1, 1, 1, 2, 2, 3, 3, 2, 3, 4, 4, 4, 5, 5, 5, 6 };
    var output: [ports.len]EffectSummary.Value = undefined;
    for (0..256) |bits| {
        var input = [_]EffectSummary.Value{ backing, backing, yes, yes, yes, anchor, anchor, yes, .absent_observation, .absent_observation, .absent_observation, .absent_observation, yes, yes, .absent_observation, .absent_observation, yes, anchor, anchor, yes, yes };
        if (bits & 1 != 0) input[7].boolean = false;
        if (bits & 2 != 0) input[6] = backing;
        if (bits & 4 != 0) input[2].boolean = false;
        if (bits & 8 != 0) input[1] = anchor;
        if (bits & 16 != 0) input[4].boolean = false;
        if (bits & 32 != 0) input[3].boolean = false;
        const expected: EffectSummary.Outcome = if (bits & 63 == 0) .normal else .{ .failure = switch (@ctz(bits)) {
            0, 2 => dead,
            1, 3 => stale,
            else => denied,
        } };
        for ([_]*const EffectSummary{ &late, &twice }, [_]bool{ false, true }) |path, early| {
            input[20].boolean = early;
            const selected_outcome: EffectSummary.Outcome = if (!early and expected == .normal) .{ .failure = @enumFromInt(3) } else expected;
            try std.testing.expectEqualDeep(selected_outcome, try merged_result.executeChecked(a, &mapping, &input, &output, 1));
            const wanted: EffectSummary.Outcome = if (early and expected == .normal) .{ .failure = @enumFromInt(3) } else expected;
            try std.testing.expectEqualDeep(wanted, try path.executeChecked(a, &mapping, &input, &output, 1));
            try std.testing.expectEqualDeep(wanted, try final.executeChecked(a, &mapping, &input, &output, 1));
        }
        const bounded_expected: EffectSummary.Outcome = if (bits & 64 != 0 and bits & 3 == 0) .{ .failure = stale } else expected;
        if (bits & 64 != 0) input[18] = backing;
        try std.testing.expectEqualDeep(bounded_expected, try through_bounds.executeChecked(a, &mapping, &input, &output, 1));
        const changed = try writing.executeChecked(a, &mapping, &input, &output, 1);
        try std.testing.expectEqual(bits & 63 == 0, changed == .normal);
        if (bits & 63 == 32) try std.testing.expectEqualDeep(EffectSummary.Outcome{ .failure = denied }, changed);
        const outcome = try readable.executeChecked(a, &mapping, &input, &output, 1);
        try std.testing.expectEqual(bits & 31 == 0, outcome == .normal);
        if (bits & 31 == 16) try std.testing.expectEqualDeep(EffectSummary.Outcome{ .failure = denied }, outcome);
        try std.testing.expectEqualDeep(expected, try checked.executeChecked(a, &mapping, &input, &output, 1));
        if (bits & 64 != 0) input[18] = backing;
        if (bits & 128 != 0) input[19].boolean = false;
        try std.testing.expectEqual(bits == 0, try bounded_write.executeChecked(a, &mapping, &input, &output, 1) == .normal);
        for ([_]*const EffectSummary{ &read_before, &read_after }) |path| {
            const observed = try path.executeChecked(a, &mapping, &input, &output, 1);
            try std.testing.expectEqual(bits & (31 | 64 | 128) == 0, observed == .normal);
        }
    }
}

test "compositional projection reconstructs all reflected writes under late aliasing" {
    const a = std.testing.allocator;
    const ports = [_]Property{
        .{ .region = 0, .kind = .occupancy },
        .{ .region = 1, .kind = .occupancy },
        .{ .region = 2, .kind = .occupancy },
    };
    var effect = build: {
        var builder = try EffectSummary.Builder.init(a, &ports, null);
        errdefer builder.effect.deinit(a);
        defer builder.deinitScratch(a);
        var value = try builder.intern(a, .{ .input = 2 });
        for (0..2) |writer| {
            value = try builder.intern(a, .{ .select = .{
                .read = 2,
                .write = @intCast(writer),
                .value = .no,
                .fallback = value,
            } });
            try builder.appendOutput(a, .no);
        }
        try builder.appendOutput(a, value);
        break :build try builder.seal(a);
    };
    defer effect.deinit(a);
    const alternatives: EffectSummary.Closure = .{ .effects = .fromOwnedSlice((&effect)[0..1]) };
    var observed = try std.DynamicBitSetUnmanaged.initEmpty(a, ports.len);
    defer observed.deinit(a);
    try alternatives.includeObservedPorts(a, &observed);
    try std.testing.expect(observed.isSet(0) and observed.isSet(1) and !observed.isSet(2));
    try std.testing.expect(!effect.framedBySelection(2, &.{ EffectSummary.discarded_result, 0, 1 }));
    var projected = try alternatives.projectUnusedInputs(a, ports[0..2]);
    defer projected.deinit(a);
    var restored = try projected.effects.items[0].rebind(a, &ports, &.{ 0, 1 });
    defer restored.deinit(a);
    for ([_][3]u32{ .{ 0, 1, 2 }, .{ 0, 1, 0 }, .{ 0, 1, 1 }, .{ 0, 0, 0 }, .{ 0, 0, 2 } }) |regions| {
        var result: [3]bool = undefined;
        try std.testing.expectEqual(null, restored.apply(&regions, &.{ true, true, true }, &result));
        try std.testing.expectEqual([3]bool{ false, false, regions[2] == 2 }, result);
    }
}

// A single borrowed field in the explicit test interfaces below.
fn testField(comptime region: u32) *const Member {
    const field = @import("place.zig").Projection{ .field = 0 };
    return comptime &.{
        .inputs = &.{
            .{ .binding = @enumFromInt(0), .property = .{ .region = 0, .kind = .generation } },
            .{ .binding = @enumFromInt(0), .property = .{ .region = region, .kind = .value_custody }, .projections = &.{ .dereference, field } },
        },
        .values = &.{},
        .path = &.{field},
    };
}

test "compositional projected and direct borrows share one store but not saved observations" {
    const a = std.testing.allocator;
    const field = Property.fieldRegion(1, true);
    const copy = Property.fieldRegion(2, false);
    const ports = [_]Property{
        .{ .region = 0, .kind = .generation },
        .{ .region = 0, .kind = .custody },
        .{ .region = field, .kind = .value_generation },
        .{ .region = field, .kind = .value_custody },
        .{ .region = 0, .kind = .generation_snapshot },
        .{ .region = copy, .kind = .value_generation },
        .{ .region = copy, .kind = .value_custody },
    };
    const prior: EffectSummary.Value = .{ .generation = .{ .invocation = 0, .name = 1 } };
    const token: EffectSummary.Value = .{ .custody = 7 };
    const entry = [_]EffectSummary.Value{ prior, token, prior, token, prior, prior, .{ .custody = 8 } };
    var out: [ports.len]EffectSummary.Value = undefined;
    const stale: DiagnosticId = @enumFromInt(17);
    for ([_]usize{ 0, 2 }) |writer| {
        const reader = 2 - writer;
        var stream: elementary.Instruction.Cursor = .{ .remaining = &.{
            .{ .operation = .{ .property = .{ .target = ports[writer], .action = .fresh } } },
            .{ .operation = .{ .property = .{ .target = ports[writer + 1], .action = .clear_custody } } },
        } };
        var update = try EffectSummary.publishInstructions(a, &ports, &stream);
        defer update.deinit(a);
        try std.testing.expect(update.reflectsWrites(reader));
        try std.testing.expect(update.reflectsWrites(reader + 1));
        var read = try update.thenInstructions(a, &.{
            .{ .operation = .{ .property = .{ .target = ports[reader], .action = .{ .require_identity = true }, .other = ports[4] } }, .diagnostic = stale },
        });
        defer read.deinit(a);
        for ([_]u32{ 0, 1 }) |member| {
            const map = [_]u32{ 0, 0, member, member, 0, 2, 2 };
            try std.testing.expectEqualDeep(EffectSummary.Outcome.normal, try update.executeChecked(a, &map, &entry, &out, 1));
            try std.testing.expectEqual(member == 0, out[reader].generation.invocation == 1);
            try std.testing.expectEqual(member == 0, out[reader + 1].custody == null);
            try std.testing.expectEqualDeep(entry[4..], out[4..]);
            const expected: EffectSummary.Outcome = if (member == 0) .{ .failure = stale } else .normal;
            try std.testing.expectEqualDeep(expected, try read.executeChecked(a, &map, &entry, &out, 1));
        }
    }
}

test "compositional projected observations distinguish position from version across copies" {
    const a = std.testing.allocator;
    const ports = [_]Property{
        .{ .region = 0, .kind = .generation_snapshot }, .{ .region = 0, .kind = .backing_valid },
        .{ .region = 1, .kind = .value_generation },    .{ .region = 2, .kind = .value_generation },
        .{ .region = 3, .kind = .reference_origin },    .{ .region = 3, .kind = .generation_snapshot },
        .{ .region = 3, .kind = .backing_valid },       .{ .region = 0, .kind = .generation },
        .{ .region = 4, .kind = .reference_origin },    .{ .region = 4, .kind = .generation_snapshot },
        .{ .region = 4, .kind = .backing_valid },
    };
    const wrong: DiagnosticId = @enumFromInt(0);
    const stale: DiagnosticId = @enumFromInt(1);
    var use: elementary.Instruction.Cursor = .{ .remaining = &.{
        .{ .operation = .{ .observe = .{ .source = .stored(3), .destination = 4 } } },
        .{ .operation = .{ .property = .{ .target = ports[8], .action = .require_location, .other = ports[2] } }, .diagnostic = wrong },
    } };
    var consumer = try EffectSummary.publishInstructions(a, &ports, &use);
    defer consumer.deinit(a);
    const token: EffectSummary.Value = .{ .generation = .{ .invocation = 0, .name = 1 } };
    const live: EffectSummary.Value = .{ .boolean = true };
    const input = [_]EffectSummary.Value{ token, live, token, token, .absent_observation, token, live, token, .absent_observation, token, live };
    var output: [ports.len]EffectSummary.Value = undefined;
    for (0..4) |bits| {
        const sibling = bits & 1 != 0;
        const renew = bits & 2 != 0;
        const capture = [_]elementary.Instruction{
            .{ .operation = .{ .observe = .{ .source = .{ .region = 0, .observation = ports[0], .projection = .{ .member = if (sibling) testField(2) else testField(1) } }, .destination = 3 } } },
            .{ .operation = .{ .property = .{ .target = ports[2], .action = .fresh } } },
        };
        var stream: elementary.Instruction.Cursor = .{ .remaining = capture[0..if (renew) @as(usize, 2) else 1] };
        var producer = try EffectSummary.publishInstructions(a, &ports, &stream);
        defer producer.deinit(a);
        var captured = try producer.then(a, &consumer);
        defer captured.deinit(a);
        var effect = try captured.thenInstructions(a, &.{
            .{ .operation = .{ .access_observation = .{ .source = .stored(ports[8].region), .use = .{ .observe = .{ .backing = stale, .temporal = stale } } } } },
        });
        defer effect.deinit(a);
        const expected: EffectSummary.Outcome = if (sibling) .{ .failure = wrong } else if (renew) .{ .failure = stale } else .normal;
        try std.testing.expectEqualDeep(expected, try effect.executeChecked(a, &.{ 0, 0, 1, 2, 3, 3, 3, 0, 4, 4, 4 }, &input, &output, 1));
    }
}

test "compositional indirect loads select the slot and the target under the same guard" {
    const a = std.testing.allocator;
    // Two containers store two occurrences of the same reference type.
    // Reaching identities are supplied by the caller, snapshots are inputs.
    const ports = [_]Property{
        .{ .region = 0, .kind = .generation },       .{ .region = 1, .kind = .generation },
        .{ .region = 2, .kind = .reference_origin }, .{ .region = 2, .kind = .generation_snapshot },
        .{ .region = 3, .kind = .reference_origin }, .{ .region = 3, .kind = .generation_snapshot },
        .{ .region = 4, .kind = .generation },       .{ .region = 4, .kind = .backing_valid },
        .{ .region = 4, .kind = .read_authority },   .{ .region = 5, .kind = .generation },
        .{ .region = 5, .kind = .backing_valid },    .{ .region = 5, .kind = .read_authority },
        .{ .region = 6, .kind = .control },          .{ .region = 7, .kind = .reference_origin },
    };
    const field = @import("place.zig").Projection{ .field = 1 };
    const path = &[_]@import("place.zig").Projection{ .dereference, field };
    const member: Member = .{
        .inputs = &.{
            .{ .binding = @enumFromInt(0), .property = ports[0] },
            .{ .binding = @enumFromInt(1), .property = ports[1] },
            .{ .binding = @enumFromInt(0), .property = ports[2], .projections = path },
            .{ .binding = @enumFromInt(0), .property = ports[3], .projections = path },
            .{ .binding = @enumFromInt(1), .property = ports[4], .projections = path },
            .{ .binding = @enumFromInt(1), .property = ports[5], .projections = path },
        },
        .values = &.{},
        .path = path[1..],
    };
    var builder = try EffectSummary.Builder.init(a, &ports, null);
    defer builder.deinitScratch(a);
    errdefer builder.effect.deinit(a);
    for (0..ports.len) |index| try builder.appendOutput(a, try builder.intern(a, switch (index) {
        2 => .{ .storage_identity = 6 },
        4 => .{ .storage_identity = 9 },
        13 => .{ .select = .{ .control = true, .read = 12, .write = 12, .value = try builder.intern(a, .{ .storage_identity = 1 }), .fallback = try builder.intern(a, .{ .storage_identity = 0 }) } },
        else => .{ .input = @intCast(index) },
    }));
    var caller = try builder.seal(a);
    builder.effect = .{};
    defer caller.deinit(a);
    const dead: DiagnosticId = @enumFromInt(1);
    const expired: DiagnosticId = @enumFromInt(2);
    const denied: DiagnosticId = @enumFromInt(3);
    const snapshot: Property = .{ .kind = .generation_snapshot, .region = 4 };
    var use: elementary.Instruction = .{ .operation = .{ .access_observation = .{
        .source = .{ .region = 4, .observation = snapshot },
        .use = .{ .read = .{ .validation = .{ .backing = dead, .temporal = expired }, .authority = denied, .occupancy = null } },
    } } };
    var callee = try EffectSummary.publishIdentity(a, &.{ snapshot, ports[6], ports[7], ports[8] });
    defer callee.deinit(a);
    var check = try callee.thenInstructions(a, &.{use});
    defer check.deinit(a);
    const referent: Selection = .{ .origin = ports[13], .through = &member };
    const call: EffectSummary.CallTransition = .{
        .coordinates = &([_]u32{EffectSummary.discarded_result} ** 4),
        .origins = &.{ .{ .origin = ports[13], .member = &member }, referent, referent, referent },
        .input_count = 4,
    };
    var composed = try call.apply(a, &caller, &check);
    defer composed.deinit(a);
    use.operation.access_observation.source = .stored(7);
    use.operation.access_observation.source.through = &member;
    var local = try caller.thenInstructions(a, &.{use});
    defer local.deinit(a);
    // A selected result backing must be separate from both containers.
    // The last field is irrelevant to separation. The intervening load is
    // essential even when a previous argument already visited the root.
    const leaf: Member = .{ .inputs = member.inputs, .values = &.{}, .path = &.{field} };
    var chain = member;
    chain.next = &leaf;
    var check_backing = try EffectSummary.Builder.init(a, &ports, &caller);
    defer check_backing.deinitScratch(a);
    errdefer check_backing.effect.deinit(a);
    try check_backing.openPrefix(a, &caller);
    check_backing.advance();
    var copy: EffectSummary.Builder.TermCopy = .{ .offset = @intCast(check_backing.effect.nodes.items.len) };
    defer copy.deinit(a);
    try std.testing.expect(try check_backing.requireSeparateBacking(a, &copy, &.{
        .{ .origin = ports[13] }, .{ .origin = ports[13], .member = &chain },
    }, 9, denied));
    for (check_backing.previous.items) |root| try check_backing.appendOutput(a, root);
    var separate = try check_backing.seal(a);
    check_backing.effect = .{};
    defer separate.deinit(a);
    const x: EffectSummary.Value = .{ .generation = .{ .name = 1, .invocation = 0 } };
    const y: EffectSummary.Value = .{ .generation = .{ .name = 2, .invocation = 0 } };
    for (0..128) |bits| {
        const second = bits & 64 != 0;
        const input = [_]EffectSummary.Value{
            x,                      y,                             .absent_observation,            if (bits & 1 != 0) x else y, .absent_observation,           if (bits & 2 != 0) y else x,
            x,                      .{ .boolean = bits & 4 != 0 }, .{ .boolean = bits & 16 != 0 }, y,                           .{ .boolean = bits & 8 != 0 }, .{ .boolean = bits & 32 != 0 },
            .{ .boolean = second }, .absent_observation,
        };
        const target = if (second) bits >> 1 else bits;
        const expected: EffectSummary.Outcome = if (target & 4 == 0) .{ .failure = dead } else if (target & 1 == 0) .{ .failure = expired } else if (target & 16 == 0) .{ .failure = denied } else .normal;
        var output: [ports.len]EffectSummary.Value = undefined;
        const mapping = &[_]u32{ 0, 1, 2, 2, 3, 3, 4, 4, 4, 5, 5, 5, 6, 7 };
        const collision: EffectSummary.Outcome = if (second) .{ .failure = denied } else .normal;
        try std.testing.expectEqualDeep(collision, try separate.executeChecked(a, mapping, &input, &output, 1));
        for ([_]*const EffectSummary{ &local, &composed }) |effect|
            try std.testing.expectEqualDeep(expected, try effect.executeChecked(a, mapping, &input, &output, 1));
    }
}

test "compositional members follow a single guarded origin in local and called reads" {
    const a = std.testing.allocator;
    const ports = [_]Property{
        .{ .region = 0, .kind = .generation },    .{ .region = 1, .kind = .generation },
        .{ .region = 2, .kind = .value_custody }, .{ .region = 3, .kind = .value_custody },
        .{ .region = 4, .kind = .control },       .{ .region = 5, .kind = .reference_origin },
    };
    const field = @import("place.zig").Projection{ .field = 0 };
    const member: Member = .{
        .inputs = &.{
            .{ .binding = @enumFromInt(0), .property = ports[0] },
            .{ .binding = @enumFromInt(1), .property = ports[1] },
            .{ .binding = @enumFromInt(0), .property = ports[2], .projections = &.{ .dereference, field } },
            .{ .binding = @enumFromInt(1), .property = ports[3], .projections = &.{ .dereference, field } },
        },
        .values = &.{},
        .path = &.{field},
    };
    var builder = try EffectSummary.Builder.init(a, &ports, null);
    defer builder.deinitScratch(a);
    errdefer builder.effect.deinit(a);
    for (0..5) |port| try builder.appendOutput(a, try builder.intern(a, .{ .input = @intCast(port) }));
    try builder.appendOutput(a, try builder.intern(a, .{ .select = .{
        .control = true,
        .read = 4,
        .write = 4,
        .value = try builder.intern(a, .{ .storage_identity = 1 }),
        .fallback = try builder.intern(a, .{ .storage_identity = 0 }),
    } }));
    var caller = try builder.seal(a);
    builder.effect = .{};
    defer caller.deinit(a);
    const missing: DiagnosticId = @enumFromInt(17);
    var local = try caller.thenInstructions(a, &.{
        .{ .operation = .{ .access_observation = .{ .source = .stored(ports[5].region), .use = .{ .available = .{ .member = &member, .kind = .value_custody, .expected = true, .diagnostic = missing } } } } },
    });
    defer local.deinit(a);
    var stream: elementary.Instruction.Cursor = .{ .remaining = &.{
        .{ .operation = .{ .property = .{ .target = ports[2], .action = .{ .require_available = true } } }, .diagnostic = missing },
    } };
    var callee = try EffectSummary.publishInstructions(a, ports[2..3], &stream);
    defer callee.deinit(a);
    const call: EffectSummary.CallTransition = .{
        .coordinates = &.{EffectSummary.discarded_result},
        .origins = &.{.{ .origin = ports[5], .member = &member }},
        .input_count = 1,
    };
    var composed = try call.apply(a, &caller, &callee);
    defer composed.deinit(a);
    const token: EffectSummary.Value = .{ .generation = .{ .name = 1, .invocation = 0 } };
    for ([_]bool{ false, true }) |right| for (0..4) |live| {
        const input = [_]EffectSummary.Value{
            token,                                           token,                 .{ .custody = if (live & 1 == 0) null else 21 },
            .{ .custody = if (live & 2 == 0) null else 31 }, .{ .boolean = right }, .absent_observation,
        };
        var output: [ports.len]EffectSummary.Value = undefined;
        const expected: EffectSummary.Outcome = if (input[if (right) 3 else 2].custody == null) .{ .failure = missing } else .normal;
        for ([_]*const EffectSummary{ &local, &composed }) |effect| {
            const result = try effect.executeChecked(a, &.{ 0, 1, 2, 3, 4, 5 }, &input, &output, 1);
            try std.testing.expectEqualDeep(expected, result);
            if (result == .normal) try std.testing.expectEqualDeep(input[2..4].*, output[2..4].*);
        }
    };
}

test "compositional version and custody checks follow only the selected field after a join" {
    const a = std.testing.allocator;
    const ports = [_]Property{
        .{ .region = 0, .kind = .generation_snapshot }, .{ .region = 0, .kind = .backing_valid },
        .{ .region = 1, .kind = .value_generation },    .{ .region = 2, .kind = .value_generation },
        .{ .region = 3, .kind = .reference_origin },    .{ .region = 3, .kind = .generation_snapshot },
        .{ .region = 3, .kind = .backing_valid },       .{ .region = 0, .kind = .generation },
        .{ .region = 0, .kind = .control },             .{ .region = 1, .kind = .value_custody },
        .{ .region = 2, .kind = .value_custody },       .{ .region = 4, .kind = .value_custody },
        .{ .region = 5, .kind = .reference_origin },    .{ .region = 5, .kind = .generation_snapshot },
        .{ .region = 5, .kind = .backing_valid },
    };
    var arms: [2]EffectSummary = undefined;
    var count: usize = 0;
    defer for (arms[0..count]) |*arm| arm.deinit(a);
    for (&arms, 0..) |*arm, i| {
        var stream: elementary.Instruction.Cursor = .{ .remaining = &.{
            .{ .operation = .{ .property = .{ .target = ports[8], .action = .{ .require = i == 1 } } } },
            .{ .operation = .{ .observe = .{ .source = .{ .region = 0, .observation = ports[0], .projection = .{ .member = if (i == 0) testField(1) else testField(2) } }, .destination = 3 } } },
        } };
        arm.* = try EffectSummary.publishInstructions(a, &ports, &stream);
        count += 1;
    }
    const branches = [_]EffectSummary.FlowEdge{ .{ .target = 1, .effect = &arms[0] }, .{ .target = 1, .effect = &arms[1] } };
    var joined = try EffectSummary.closeFlow(a, &ports, &.{ &branches, &.{} }, 0, 1);
    defer joined.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), joined.effects.items.len);
    const stale: DiagnosticId = @enumFromInt(7);
    const left: EffectSummary.Value = .{ .generation = .{ .invocation = 0, .name = 1 } };
    const right: EffectSummary.Value = .{ .generation = .{ .invocation = 0, .name = 2 } };
    const yes: EffectSummary.Value = .{ .boolean = true };
    var output: [ports.len]EffectSummary.Value = undefined;
    const missing: DiagnosticId = @enumFromInt(8);
    const mapping = [_]u32{ 0, 0, 1, 2, 3, 3, 3, 0, 0, 1, 2, 4, 5, 5, 5 };
    const initial = [_]EffectSummary.Value{ left, yes, left, right, .absent_observation, left, yes, left, yes, .{ .custody = null }, .{ .custody = null }, .{ .custody = 33 }, .absent_observation, left, yes };
    for (0..2) |renew| for ([_]bool{ false, true }) |required| {
        var checked = try joined.effects.items[0].thenInstructions(a, &.{
            .{ .operation = .{ .property = .{ .target = ports[2 + renew], .action = .fresh } } },
            .{ .operation = .{ .access_observation = .{ .source = .stored(ports[4].region), .use = .{ .observe = .{ .backing = stale, .temporal = stale } } } } },
            .{ .operation = .{ .access_observation = .{ .source = .stored(ports[4].region), .use = .{ .available = .{ .kind = .value_custody, .expected = required, .diagnostic = missing } } } } },
        });
        defer checked.deinit(a);
        for (0..2) |selected| for (0..4) |owners| {
            var input = initial;
            input[8] = .{ .boolean = selected == 1 };
            input[9] = .{ .custody = if (owners & 1 != 0) 11 else null };
            input[10] = .{ .custody = if (owners & 2 != 0) 22 else null };
            const held = (owners & (@as(usize, 1) << @intCast(selected))) != 0;
            const expected: EffectSummary.Outcome = if (selected == renew) .{ .failure = stale } else if (held != required) .{ .failure = missing } else .normal;
            try std.testing.expectEqualDeep(expected, try checked.executeChecked(a, &mapping, &input, &output, 1));
            if (expected == .normal) try std.testing.expectEqualDeep(input[9..11].*, output[9..11].*);
        };
    };

    const occupied: DiagnosticId = @enumFromInt(9);
    var moved = try joined.effects.items[0].thenInstructions(a, &.{
        .{ .operation = .{ .observe = .{ .source = .stored(3), .destination = 5 } } },
        .{ .operation = .{ .access_observation = .{ .source = .stored(ports[4].region), .use = .{ .commit = .{
            .source = ports[11],
            .occupied = occupied,
            .empty_source = missing,
        } } } } },
        .{ .operation = .{ .access_observation = .{ .source = .stored(ports[4].region), .use = .{ .observe = .{ .backing = stale, .temporal = stale } } } } },
    });
    defer moved.deinit(a);
    var old = try moved.thenInstructions(a, &.{
        .{ .operation = .{ .access_observation = .{ .source = .stored(ports[12].region), .use = .{ .observe = .{ .backing = stale, .temporal = stale } } } } },
    });
    defer old.deinit(a);
    // Renewal follows the writer only. Its enclosing observation
    // remains the one captured before either commitment.
    const expired: DiagnosticId = @enumFromInt(10);
    var parent = try moved.thenInstructions(a, &.{
        .{ .operation = .{ .property = .{ .target = ports[7], .action = .fresh } } },
        .{ .operation = .{ .access_observation = .{ .source = .stored(ports[4].region), .use = .{ .commit = null } } } },
        .{ .operation = .{ .access_observation = .{ .source = .stored(ports[4].region), .use = .{ .observe = .{ .backing = expired, .temporal = expired } } } } },
    });
    defer parent.deinit(a);
    const shared = [_]u32{ 0, 1, 2, 2, 4, 5, 6, 7, 8, 9, 9, 11, 12, 13, 14 };
    var read_only = try joined.effects.items[0].rebind(a, &ports, &shared);
    defer read_only.deinit(a);
    try std.testing.expectError(error.UnsupportedProjection, moved.rebind(a, &ports, &shared));
    var caller = try EffectSummary.publishIdentity(a, &ports);
    defer caller.deinit(a);
    var swapped = try caller.thenBound(a, &moved, &.{ 0, 1, 3, 2, 4, 5, 6, 7, 8, 10, 9, 11, 12, 13, 14 });
    defer swapped.deinit(a);
    for (0..2) |selected| for (0..8) |owners| {
        var input = initial;
        input[8] = .{ .boolean = selected == 1 };
        for (0..3) |n| input[9 + n] = .{ .custody = if (owners & (@as(usize, 1) << @intCast(n)) != 0) 11 * (n + 1) else null };
        const expected: EffectSummary.Outcome = if (input[9 + selected].custody != null) .{ .failure = occupied } else if (input[11].custody == null) .{ .failure = missing } else .normal;
        try std.testing.expectEqualDeep(expected, try moved.executeChecked(a, &mapping, &input, &output, 1));
        var caller_input = input;
        caller_input[8].boolean = !input[8].boolean;
        var caller_output: [ports.len]EffectSummary.Value = undefined;
        try std.testing.expectEqualDeep(expected, try swapped.executeChecked(a, &mapping, &caller_input, &caller_output, 1));
        if (expected != .normal) continue;
        caller_output[8] = output[8];
        try std.testing.expectEqualDeep(output, caller_output);
        try std.testing.expectEqualDeep(input[11], output[9 + selected]);
        try std.testing.expect(output[11].custody == null);
        try std.testing.expectEqualDeep(input[10 - selected], output[10 - selected]);
        try std.testing.expectEqualDeep(input[3 - selected], output[3 - selected]);
        try std.testing.expectEqualDeep(input[7], output[7]);
        try std.testing.expect(!std.meta.eql(input[2 + selected], output[2 + selected]));
        try std.testing.expectEqualDeep(EffectSummary.Outcome{ .failure = expired }, try parent.executeChecked(a, &mapping, &input, &output, 1));
        try std.testing.expectEqualDeep(EffectSummary.Outcome{ .failure = stale }, try old.executeChecked(a, &mapping, &input, &output, 1));
    };
}

test "compositional structural copies retain the field and parent observations independently" {
    const a = std.testing.allocator;
    const ports = [_]Property{
        .{ .region = 0, .kind = .generation },          .{ .region = 0, .kind = .generation_snapshot }, .{ .region = 0, .kind = .backing_valid },
        .{ .region = 1, .kind = .value_generation },    .{ .region = 2, .kind = .value_generation },    .{ .region = 3, .kind = .reference_origin },
        .{ .region = 3, .kind = .generation_snapshot }, .{ .region = 3, .kind = .backing_valid },       .{ .region = 4, .kind = .reference_origin },
        .{ .region = 4, .kind = .generation_snapshot }, .{ .region = 4, .kind = .backing_valid },
    };
    const stale: DiagnosticId = @enumFromInt(0);
    const dead: DiagnosticId = @enumFromInt(1);
    var stream: elementary.Instruction.Cursor = .{ .remaining = &.{
        .{ .operation = .{ .observe = .{ .source = .{ .region = 0, .observation = ports[1], .projection = .{ .member = testField(1) } }, .destination = 3 } } },
    } };
    var captured = try EffectSummary.publishInstructions(a, &ports, &stream);
    defer captured.deinit(a);
    const token: EffectSummary.Value = .{ .generation = .{ .invocation = 0, .name = 1 } };
    const live: EffectSummary.Value = .{ .boolean = true };
    const input = [_]EffectSummary.Value{ token, token, live, token, token, .absent_observation, token, live, .absent_observation, token, live };
    var output: [ports.len]EffectSummary.Value = undefined;
    for ([_]usize{ 0, 3, 4, 2 }) |changed| {
        var checked = try captured.thenInstructions(a, &.{
            .{ .operation = .{ .property = .{ .target = ports[changed], .action = if (changed == 2) .{ .set = false } else .fresh } } },
            .{ .operation = .{ .observe = .{ .source = .stored(3), .destination = 4 } } },
            .{ .operation = .{ .access_observation = .{ .source = .stored(ports[8].region), .use = .{ .observe = .{ .backing = dead, .temporal = stale } } } } },
        });
        defer checked.deinit(a);
        const expected: EffectSummary.Outcome = if (changed == 4) .normal else .{ .failure = if (changed == 2) dead else stale };
        try std.testing.expectEqualDeep(expected, try checked.executeChecked(a, &.{ 0, 0, 0, 1, 2, 3, 3, 3, 4, 4, 4 }, &input, &output, 1));
    }
}

test "compositional origin updates survive a forwarded alias and reject competing exports" {
    const a = std.testing.allocator;
    const ports = [_]Property{
        .{ .region = 0, .kind = .reference_origin },
        .{ .region = 1, .kind = .reference_origin },
        .{ .region = 2, .kind = .reference_origin },
    };
    var instructions: InstructionList = .{};
    defer instructions.deinit(a);
    try instructions.emitFrom(a, ports[1], ports[0], .copy);
    var transfer = try EffectSummary.publish(a, &instructions, &ports);
    defer transfer.deinit(a);
    var result = try transfer.rebind(a, ports[0..2], &.{ 0, 1, 1 });
    defer result.deinit(a);
    try std.testing.expectEqual(@as(?u32, 0), result.exitEntryCoordinate(1));
    try instructions.emit(a, ports[2], .clear_observation);
    var competing = try EffectSummary.publish(a, &instructions, &ports);
    defer competing.deinit(a);
    try std.testing.expectError(error.ConflictingObservationUpdates, competing.rebind(a, ports[0..2], &.{ 0, 1, 1 }));
}

test "compositional absent storage drops dead alias reflections but retains access failures" {
    const allocator = std.testing.allocator;
    const ports = [_]Property{
        .{ .region = 0, .kind = .generation },
        .{ .region = 1, .kind = .generation },
        .{ .region = 0, .kind = .backing_valid },
    };
    const renew: elementary.Instruction = .{ .operation = .{ .property = .{ .target = ports[1], .action = .fresh } } };
    const read: elementary.Instruction = .{
        .operation = .{ .property = .{ .target = ports[2], .action = .{ .require = true } } },
        .diagnostic = @enumFromInt(17),
    };
    const binding = [_]u32{ EffectSummary.absent_input, 0, EffectSummary.absent_input };
    for ([_]bool{ false, true }) |checked| {
        var cursor: elementary.Instruction.Cursor = .{ .remaining = if (checked) &.{ read, renew } else &.{renew} };
        var body = try EffectSummary.publishInstructions(allocator, &ports, &cursor);
        defer body.deinit(allocator);
        try std.testing.expect(body.reflectsWrites(0));
        var result = try body.composeCall(allocator, ports[1..2], &binding, null, null, ports.len, null);
        defer result.deinit(allocator);
        try std.testing.expectEqual(!checked, result.has_normal_exit);
        if (checked) {
            try std.testing.expectEqual(@as(?DiagnosticId, @enumFromInt(17)), result.checks.items[0].origin);
        } else {
            try std.testing.expect(result.nodes.items[@intFromEnum(result.outputs.items[0])] == .fresh);
        }
    }
}

test "compositional absent referent frames custody but supplies no token" {
    const allocator = std.testing.allocator;
    const token: Property = .{ .region = 0, .kind = .custody };
    const binding = [_]u32{EffectSummary.absent_input};
    var idle: elementary.Instruction.Cursor = .{ .remaining = &.{} };
    var frame = try EffectSummary.publishInstructions(allocator, &.{token}, &idle);
    defer frame.deinit(allocator);
    var empty = try frame.composeCall(allocator, &.{}, &binding, null, null, 1, null);
    defer empty.deinit(allocator);
    try std.testing.expect(empty.has_normal_exit);
    try std.testing.expectEqual(0, empty.outputs.items.len);

    for ([_]elementary.Instruction{
        .{ .operation = .{ .property = .{ .target = token, .action = .{ .require_available = true } } }, .diagnostic = @enumFromInt(0) },
        .{ .operation = .{ .property = .{ .target = token, .action = .destroy_custody } }, .diagnostic = @enumFromInt(1) },
    }) |operation| {
        var stream: elementary.Instruction.Cursor = .{ .remaining = &.{operation} };
        var body = try EffectSummary.publishInstructions(allocator, &.{token}, &stream);
        defer body.deinit(allocator);
        try std.testing.expectError(error.UnsupportedBody, body.composeCall(allocator, &.{}, &binding, null, null, 1, null));
    }
}

test "compositional lifetime projection is idempotent and preserves the entry snapshot" {
    const a = std.testing.allocator;
    const ports = [_]Property{
        .{ .region = 1, .kind = .reference_origin },
        .{ .region = 1, .kind = .generation_snapshot },
        .{ .region = 1, .kind = .backing_valid },
        .{ .region = 2, .kind = .reference_origin },
    };
    var stream: elementary.Instruction.Cursor = .{ .remaining = &.{
        .{ .operation = .{ .observe = .{ .destination = 1, .source = .stored(1), .mode = .lifetime } } },
    } };
    var project = try EffectSummary.publishInstructions(a, &ports, &stream);
    defer project.deinit(a);
    var twice = try project.then(a, &project);
    defer twice.deinit(a);
    try std.testing.expectEqual(project.nodes.items.len, twice.nodes.items.len);
    try std.testing.expect(twice.exitForwardsEntry(1));
    try std.testing.expect(twice.exitForwardsEntry(2));
    const origin = twice.nodes.items[@intFromEnum(twice.outputs.items[0])];
    try std.testing.expectEqual(@as(u32, 0), twice.nodes.items[@intFromEnum(origin.lifetime_root)].input);
    try std.testing.expect(try twice.selectedStorage(a, ports[0], .contents) == null);
    var compare: elementary.Instruction.Cursor = .{ .remaining = &.{
        .{ .operation = .{ .property = .{ .target = ports[0], .other = ports[3], .action = .{ .require_identity = true } } }, .diagnostic = @enumFromInt(0) },
    } };
    var check = try EffectSummary.publishInstructions(a, &ports, &compare);
    defer check.deinit(a);
    try std.testing.expectError(error.UnsupportedInheritedAccess, twice.then(a, &check));
}

test "compositional reflection preserves last writer across late aliasing" {
    const a = std.testing.allocator;
    const ports = [_]Property{
        .{ .region = 0, .kind = .occupancy },
        .{ .region = 1, .kind = .occupancy },
        .{ .region = 2, .kind = .occupancy },
    };
    var stream: elementary.Instruction.Cursor = .{ .remaining = &.{
        .{ .operation = .{ .property = .{ .target = ports[0], .action = .{ .set = false } } } },
        .{ .operation = .{ .property = .{ .target = ports[1], .action = .{ .set = true } } } },
    } };
    var effect = try EffectSummary.publishInstructions(a, &ports, &stream);
    defer effect.deinit(a);
    try std.testing.expect(effect.reflectsWrites(2));
    try std.testing.expect(!effect.reflectsWrites(0));
    var decisions: EffectSummary.BoundView.Decisions = .{};
    var view: EffectSummary.BoundView = .{ .effect = &effect, .ports = &ports, .binding = &.{ 0, 1, 0 }, .decisions = &decisions };
    try std.testing.expect(!try view.preservesEntry(2));
    view.binding = &.{ 0, EffectSummary.discarded_result, 2 };
    try std.testing.expect(!try view.preservesEntry(2));
    const closure: EffectSummary.Closure = .{ .effects = .fromOwnedSlice((&effect)[0..1]) };
    var projected = try closure.projectUnusedInputs(a, ports[0..2]);
    defer projected.deinit(a);
    var restored = try projected.effects.items[0].rebind(a, &ports, &.{ 0, 1 });
    defer restored.deinit(a);
    // The value reflected from 0 can still carry the earlier write
    // through 1. A miss on 1 rules it out in both compared terms.
    var again = try restored.thenInstructions(a, &.{
        .{ .operation = .{ .property = .{ .target = ports[1], .action = .{ .set = false } } } },
    });
    defer again.deinit(a);
    try std.testing.expect(again.reflectsWrites(2));
    for ([_][3]u32{ .{ 0, 1, 2 }, .{ 0, 1, 0 }, .{ 0, 1, 1 }, .{ 0, 0, 0 }, .{ 0, 0, 2 } }) |regions| {
        for ([_]bool{ false, true }) |initial| {
            var result: [3]bool = undefined;
            try std.testing.expectEqual(null, restored.apply(&regions, &@as([3]bool, @splat(initial)), &result));
            for (regions, result) |region, actual| {
                const expected = if (region == regions[1]) true else if (region == regions[0]) false else initial;
                try std.testing.expectEqual(expected, actual);
            }
            try std.testing.expectEqual(null, again.apply(&regions, &@as([3]bool, @splat(initial)), &result));
            for (regions, result) |region, actual| {
                try std.testing.expectEqual(initial and region != regions[0] and region != regions[1], actual);
            }
        }
    }
}

test "compositional lexical frame requires evidence for a constant alias miss" {
    const a = std.testing.allocator;
    const ports = [_]Property{
        .{ .region = 0, .kind = .occupancy },
        .{ .region = 1, .kind = .occupancy },
    };
    for ([_]bool{ false, true }) |checked| {
        var effect = build: {
            var builder = try EffectSummary.Builder.init(a, &ports, null);
            errdefer builder.effect.deinit(a);
            defer builder.deinitScratch(a);
            if (checked) {
                const entry = try builder.intern(a, .{ .input = 0 });
                try std.testing.expect(try builder.recordCheck(a, .{ .operand = entry, .expected = true, .origin = @enumFromInt(0) }));
            }
            const output = try builder.intern(a, .{ .select = .{
                .read = 0,
                .write = 1,
                .value = .no,
                .fallback = .yes,
            } });
            try builder.appendOutput(a, output);
            try builder.appendOutput(a, .no);
            break :build try builder.seal(a);
        };
        defer effect.deinit(a);
        var actual = ports;
        actual[0].region = Property.lexicalRegion(0);
        var decisions: EffectSummary.BoundView.Decisions = .{};
        var view: EffectSummary.BoundView = .{ .effect = &effect, .ports = &actual, .binding = &.{ 0, 1 }, .decisions = &decisions };
        try std.testing.expectEqual(checked, try view.preservesEntry(0));
        for ([_]u32{ 0, EffectSummary.discarded_result, EffectSummary.symbolic_storage, EffectSummary.absent_input }) |writer| {
            view.binding = &.{ 0, writer };
            try std.testing.expect(!try view.preservesEntry(0));
        }
        // Distinct coordinates without a local identity still may alias.
        view.ports = &ports;
        view.binding = &.{ 0, 1 };
        try std.testing.expect(!try view.preservesEntry(0));
    }
}

test "compositional value transfer binds directly to lexical custody and occupancy" {
    const allocator = std.testing.allocator;
    const value = [_]Property{
        .{ .region = 0, .kind = .value_custody },
        .{ .region = 0, .kind = .value_occupied },
    };
    const place = [_]Property{
        .{ .region = Property.lexicalRegion(3), .kind = .occupancy },
        .{ .region = Property.lexicalRegion(3), .kind = .custody },
    };
    var create: InstructionList = .{};
    defer create.deinit(allocator);
    try create.emit(allocator, value[0], .acquire_custody);
    try create.emit(allocator, value[1], .{ .set = true });
    var producer = try EffectSummary.publish(allocator, &create, &value);
    defer producer.deinit(allocator);
    var live = try producer.composeBound(allocator, &place, &.{ 1, 0 }, null, null);
    defer live.deinit(allocator);
    const vacant = [_]EffectSummary.Value{ .{ .boolean = false }, .{ .custody = null } };
    var output: [2]EffectSummary.Value = undefined;
    try std.testing.expectEqual(.normal, try live.executeChecked(allocator, &.{ 3, 3 }, &vacant, &output, 1));
    try std.testing.expect(output[0].boolean and output[1].custody != null);

    var take: InstructionList = .{};
    defer take.deinit(allocator);
    try take.emit(allocator, value[0], .{ .require_available = true });
    try take.emit(allocator, value[0], .clear_custody);
    try take.emit(allocator, value[1], .{ .set = false });
    var consumer = try EffectSummary.publish(allocator, &take, &value);
    defer consumer.deinit(allocator);
    var moved = try consumer.composeBound(allocator, &place, &.{ 1, 0 }, &live, null);
    defer moved.deinit(allocator);
    try std.testing.expectEqual(.normal, try moved.executeChecked(allocator, &.{ 3, 3 }, &vacant, &output, 1));
    try std.testing.expectEqualDeep(vacant, output);

    // Independent value coordinates cannot be substituted by arbitrary
    // external storage that could alias another input later.
    var external = place;
    for (&external) |*port| port.region = 3;
    try std.testing.expectError(error.InvalidInterface, producer.composeBound(allocator, &external, &.{ 1, 0 }, null, null));
}

test "compositional Virtual captures distinguish shape from a denied grant across calls" {
    const a = std.testing.allocator;
    const ports = [_]Property{
        .{ .region = 0, .kind = .generation },
        .{ .region = 0, .kind = .authority },
    };
    const grant: elementary.Instruction = .{ .operation = .{ .property = .{ .target = ports[1], .action = .{ .require = true } } }, .diagnostic = @enumFromInt(5) };
    var stream: elementary.Instruction.Cursor = .{ .remaining = &.{grant} };
    var model = try EffectSummary.publishInstructions(a, &ports, &stream);
    defer model.deinit(a);
    const frame: EffectSummary.CaptureFrame = .{ .first = 0, .end = 2, .anchor = 0 };
    var dispatch = try frame.dispatch(a, &.{model}, ports.len);
    defer dispatch.deinit(a);
    try std.testing.expectEqual(2, dispatch.effects.items.len);
    for (dispatch.effects.items, 0..) |*effect, i| {
        var wrapper = try effect.rebind(a, &ports, &.{ 0, 1 });
        defer wrapper.deinit(a);
        // Denying an existing grant never selects the capture-free row.
        for ([_]bool{ false, true }) |allowed| {
            const input = [_]EffectSummary.Value{ .{ .generation = .{ .invocation = 0, .name = 1 } }, .{ .boolean = allowed } };
            const expected: EffectSummary.Outcome = if (i == 1) .disabled else if (allowed) .normal else .{ .failure = @enumFromInt(5) };
            try std.testing.expectEqualDeep(expected, wrapper.checkEntry(&.{ 3, 3 }, &input, 1, null));
        }
        var absent = try wrapper.rebind(a, &.{}, &.{ EffectSummary.absent_role, EffectSummary.absent_role });
        defer absent.deinit(a);
        try std.testing.expectEqual(i == 1, absent.has_normal_exit);
        try std.testing.expectEqual(0, absent.checks.items.len);
    }
}

test "compositional Virtual only a structural omission eliminates an alias edge" {
    const a = std.testing.allocator;
    const ports = [_]Property{
        .{ .region = 0, .kind = .occupancy },
        .{ .region = 1, .kind = .occupancy },
    };
    var stream: elementary.Instruction.Cursor = .{ .remaining = &.{
        .{ .operation = .{ .require_separation = .{ .operands = ports, .relation = .identity } }, .diagnostic = @enumFromInt(7) },
        .{ .operation = .{ .property = .{ .target = ports[1], .action = .{ .require = true } } }, .diagnostic = @enumFromInt(7) },
    } };
    var source = try EffectSummary.publishInstructions(a, &ports, &stream);
    defer source.deinit(a);
    try std.testing.expectError(error.UnsupportedBody, source.rebind(a, ports[1..], &.{ EffectSummary.absent_input, 0 }));
    var projected = try source.rebind(a, ports[1..], &.{ EffectSummary.absent_role, 0 });
    defer projected.deinit(a);
    try std.testing.expectEqualDeep(EffectSummary.Outcome.normal, projected.checkEntry(&.{1}, &[_]bool{true}, 0, null));
    const failed: EffectSummary.Outcome = .{ .failure = @enumFromInt(7) };
    try std.testing.expectEqualDeep(failed, projected.checkEntry(&.{1}, &[_]bool{false}, 0, null));
    try std.testing.expectEqualDeep(failed, source.checkEntry(&.{ 1, 1 }, &[_]bool{ true, true }, 0, null));

    var stream_write: elementary.Instruction.Cursor = .{ .remaining = &.{
        .{ .operation = .{ .property = .{ .target = ports[0], .action = .{ .set = false } } } },
    } };
    var writer = try EffectSummary.publishInstructions(a, &ports, &stream_write);
    defer writer.deinit(a);
    try std.testing.expectError(error.UnsupportedProjection, writer.rebind(a, ports[1..], &.{ EffectSummary.absent_role, 0 }));
}

test "compositional Virtual refinement preserves storage partitions across local numbering" {
    const a = std.testing.allocator;
    var empty: elementary.Instruction.Cursor = .{ .remaining = &.{} };
    const original = [_]Property{ .{ .region = 1, .kind = .occupancy }, .{ .region = 1, .kind = .authority } };
    var model = try EffectSummary.publishInstructions(a, &original, &empty);
    defer model.deinit(a);
    for ([_][2]u32{
        .{ 7, 7 },                                                         .{ 7, 8 },
        .{ Property.fieldRegion(1, true), Property.fieldRegion(1, true) }, .{ Property.fieldRegion(1, false), Property.fieldRegion(1, false) },
        .{ Property.lexicalRegion(1), Property.lexicalRegion(1) },
    }, 0..) |names, i| {
        var renamed = original;
        for (&renamed, names) |*port, name| port.region = name;
        var provider = try EffectSummary.publishInstructions(a, &renamed, &empty);
        defer provider.deinit(a);
        try std.testing.expectEqual(i == 0, try provider.refinesContract(a, &model, &.{}));
        try std.testing.expectEqual(i == 0, try model.refinesContract(a, &provider, &.{}));
    }
}

test "compositional Virtual refinement is directional and respects the obligation frontier" {
    const allocator = std.testing.allocator;
    const occupied: Property = .{ .region = 0, .kind = .occupancy };
    const grant: Property = .{ .region = 0, .kind = .authority };
    const ports = [_]Property{ occupied, grant };
    const demand: elementary.Instruction = .{ .operation = .{ .property = .{ .target = occupied, .action = .{ .require = true } } }, .diagnostic = @enumFromInt(0) };
    const write: elementary.Instruction = .{ .operation = .{ .property = .{ .target = grant, .action = .{ .require = true } } }, .diagnostic = @enumFromInt(1) };
    var empty: elementary.Instruction.Cursor = .{ .remaining = &.{} };
    var weak = try EffectSummary.publishInstructions(allocator, &ports, &empty);
    defer weak.deinit(allocator);
    var read: elementary.Instruction.Cursor = .{ .remaining = &.{demand} };
    var strong = try EffectSummary.publishInstructions(allocator, &ports, &read);
    defer strong.deinit(allocator);
    try std.testing.expect(try weak.refinesContract(allocator, &strong, &.{}));
    try std.testing.expect(!try strong.refinesContract(allocator, &weak, &.{}));
    var exclusive: elementary.Instruction.Cursor = .{ .remaining = &.{ write, demand } };
    var writer = try EffectSummary.publishInstructions(allocator, &ports, &exclusive);
    defer writer.deinit(allocator);
    try std.testing.expect(!try writer.refinesContract(allocator, &strong, &.{}));
    try std.testing.expect(try writer.refinesContract(allocator, &strong, &.{1}));
    try std.testing.expect(!try writer.refinesContract(allocator, &weak, &.{1}));
    var stop: elementary.Instruction.Cursor = .{ .remaining = &.{.{ .operation = .stop }} };
    var terminal = try EffectSummary.publishInstructions(allocator, &ports, &stop);
    defer terminal.deinit(allocator);
    try std.testing.expect(!try weak.refinesContract(allocator, &terminal, &.{}));
    var failure = try strong.then(allocator, &terminal);
    defer failure.deinit(allocator);
    try std.testing.expect(!try failure.refinesContract(allocator, &terminal, &.{}));
}

test "compositional memory frontier only commutes independent writes" {
    const allocator = std.testing.allocator;
    const a: Property = .{ .region = 1, .kind = .occupancy };
    const b: Property = .{ .region = 2, .kind = .occupancy };
    const observer: Property = .{ .region = 3, .kind = .occupancy };
    const ports = [_]Property{ a, b, observer };
    const separation: elementary.Instruction = .{ .operation = .{ .require_separation = .{ .relation = .identity, .operands = .{ a, b } } }, .diagnostic = @enumFromInt(0) };
    const clear: elementary.Instruction = .{ .operation = .{ .property = .{ .target = a, .action = .{ .set = false } } } };
    const fill: elementary.Instruction = .{ .operation = .{ .property = .{ .target = b, .action = .{ .set = true } } } };
    for ([_]bool{ true, false }) |independent| {
        const start: usize = @intFromBool(!independent);
        var forward: elementary.Instruction.Cursor = .{ .remaining = ([_]elementary.Instruction{ separation, clear, fill })[start..] };
        var reverse: elementary.Instruction.Cursor = .{ .remaining = ([_]elementary.Instruction{ separation, fill, clear })[start..] };
        var left = try EffectSummary.publishInstructions(allocator, &ports, &forward);
        defer left.deinit(allocator);
        var right = try EffectSummary.publishInstructions(allocator, &ports, &reverse);
        defer right.deinit(allocator);
        try std.testing.expectEqual(independent, try left.refinesContract(allocator, &right, &.{}));
        try std.testing.expectEqual(independent, try right.refinesContract(allocator, &left, &.{}));
    }
}

test "compositional discharge is observable until its entry token becomes local" {
    const allocator = std.testing.allocator;
    const token: Property = .{ .kind = .custody, .region = 0 };
    const ports = [_]Property{token};
    var destroy: elementary.Instruction.Cursor = .{ .remaining = &.{.{
        .operation = .{ .property = .{ .target = token, .action = .destroy_custody } },
        .diagnostic = @enumFromInt(0),
    }} };
    var sink = try EffectSummary.publishInstructions(allocator, &ports, &destroy);
    defer sink.deinit(allocator);
    var move: InstructionList = .{};
    defer move.deinit(allocator);
    try move.emit(allocator, token, .{ .require_available = true });
    try move.emit(allocator, token, .clear_custody);
    var empty = try EffectSummary.publish(allocator, &move, &ports);
    defer empty.deinit(allocator);
    try std.testing.expect(!try sink.refinesContract(allocator, &empty, &.{}));
    try std.testing.expect(sink.checks.items[0].use == .destroy);

    var repeat = try sink.then(allocator, &sink);
    defer repeat.deinit(allocator);
    try std.testing.expect(!repeat.has_normal_exit);
    const live = [_]EffectSummary.Value{.{ .custody = 7 }};
    var output: [1]EffectSummary.Value = undefined;
    try std.testing.expect(try repeat.executeChecked(allocator, &.{0}, &live, &output, 1) == .failure);

    var create: InstructionList = .{};
    defer create.deinit(allocator);
    try create.emit(allocator, token, .acquire_custody);
    var local = try EffectSummary.publish(allocator, &create, &ports);
    defer local.deinit(allocator);
    var closed = try local.then(allocator, &sink);
    defer closed.deinit(allocator);
    for (closed.checks.items) |check| try std.testing.expect(check.use == .predicate);
    try std.testing.expect(try closed.exitProvesVacantCustody(allocator, 0, null));
}

test "compositional destruction forgets only choices entirely local to this call" {
    const a = std.testing.allocator;
    const ports = [_]Property{
        .{ .region = 0, .kind = .control },
        .{ .region = 1, .kind = .custody },
        .{ .region = 2, .kind = .control },
    };
    const Case = enum { local, entry, possibly_vacant };
    for (std.enums.values(Case)) |case| {
        var builder = try EffectSummary.Builder.init(a, &ports, null);
        defer builder.effect.deinit(a);
        defer builder.deinitScratch(a);
        const first = try builder.freshIdentity(a, .fresh_custody);
        const second = if (case == .entry) try builder.intern(a, .{ .input = 1 }) else try builder.freshIdentity(a, .fresh_custody);
        const vacant = try builder.intern(a, .vacant_custody);
        // The vacant arm is unreachable only under this earlier decision.
        if (case != .possibly_vacant) {
            const active = try builder.intern(a, .{ .input = 2 });
            try std.testing.expect(try builder.recordCheck(a, .{ .operand = active, .expected = true, .origin = null }));
        }
        const guarded = try EffectSummary.Closure.choose(&builder, a, 2, second, vacant);
        const token = try EffectSummary.Closure.choose(&builder, a, 0, first, guarded);
        // A proof of availability cannot discharge an incoming token.
        if (case == .entry) try std.testing.expect(try builder.recordCheck(a, .{
            .operand = token,
            .expected = false,
            .origin = @enumFromInt(0),
            .other = vacant,
        }));
        const before = builder.effect.checks.items.len;
        try std.testing.expect(try builder.recordCheck(a, .{
            .operand = token,
            .expected = false,
            .origin = @enumFromInt(1),
            .other = vacant,
            .use = .destroy,
        }));
        if (case == .local) {
            try std.testing.expectEqual(before, builder.effect.checks.items.len);
        } else {
            try std.testing.expectEqual(before + 1, builder.effect.checks.items.len);
            const use = builder.effect.checks.items[before];
            try std.testing.expect(use.use == .destroy);
            try std.testing.expectEqual(token, use.operand);
        }
    }
}

test "compositional custody moves preserve identity across storage and value boundaries" {
    const a = std.testing.allocator;
    inline for (.{ Property.Kind.custody, Property.Kind.value_custody }) |source_kind| {
        inline for (.{ Property.Kind.custody, Property.Kind.value_custody }) |target_kind| {
            const source: Property = .{ .region = 0, .kind = source_kind };
            const target: Property = .{ .region = 1, .kind = target_kind };
            const ports = [_]Property{ source, target };
            var duplicate: InstructionList = .{};
            defer duplicate.deinit(a);
            try duplicate.emitFrom(a, target, source, .copy);
            try std.testing.expectError(error.InvalidProperty, EffectSummary.publish(a, &duplicate, &ports));

            var code: InstructionList = .{};
            defer code.deinit(a);
            try code.emitFrom(a, target, source, .move_linear);
            var move = try EffectSummary.publish(a, &code, &ports);
            defer move.deinit(a);
            const vacant: EffectSummary.Value = .{ .custody = null };
            const held: EffectSummary.Value = .{ .custody = 42 };
            const other: EffectSummary.Value = .{ .custody = 17 };
            var output: [2]EffectSummary.Value = undefined;
            for ([_]EffectSummary.Value{ vacant, held }) |input| {
                try std.testing.expectEqual(.normal, try move.executeChecked(a, &.{ 0, 1 }, &.{ input, vacant }, &output, 1));
                try std.testing.expectEqualDeep([_]EffectSummary.Value{ vacant, input }, output);
                try std.testing.expectEqualDeep(EffectSummary.Outcome{ .failure = @enumFromInt(0) }, try move.executeChecked(a, &.{ 0, 1 }, &.{ input, other }, &output, 1));
            }
        }
    }
}

test "compositional access bounds never confuse entitlement with the actual write" {
    const a = std.testing.allocator;
    const port: Property = .{ .region = 0, .kind = .authority };
    var none = try std.DynamicBitSetUnmanaged.initEmpty(a, 1);
    defer none.deinit(a);
    const retained: EffectSummary.AccessBounds = .{ .writable = &none, .retains_checks = true };
    var identity = try EffectSummary.publishIdentity(a, &.{port});
    defer identity.deinit(a);
    var authorization = try identity.thenInstructions(a, &.{.{
        .operation = .{ .property = .{ .target = port, .action = .authorize } },
        .diagnostic = @enumFromInt(0),
    }});
    defer authorization.deinit(a);
    try std.testing.expect(authorization.requiresOnlyAccess(retained));
    try std.testing.expect(!authorization.requiresOnlyAccess(.{ .writable = &none }));
    try std.testing.expect(authorization.checkEntry(&.{0}, &[_]bool{false}, 1, null) == .failure);
    var write = try identity.thenInstructions(a, &.{.{
        .operation = .{ .property = .{ .target = port, .action = .{ .require = true } } },
        .diagnostic = @enumFromInt(1),
    }});
    defer write.deinit(a);
    var both = try authorization.then(a, &write);
    defer both.deinit(a);
    try std.testing.expect(!both.requiresOnlyAccess(retained));
    try std.testing.expect(try authorization.refinesContract(a, &write, &.{}));
    try std.testing.expect(!try write.refinesContract(a, &authorization, &.{}));
    try std.testing.expect(!try both.refinesContract(a, &authorization, &.{}));
}

test "compositional access bounds cannot erase a capture validation with its owner" {
    const a = std.testing.allocator;
    const ports = [_]Property{
        .{ .region = 0, .kind = .value_occupied },
        .{ .region = 1, .kind = .backing_valid },
        .{ .region = 1, .kind = .generation },
        .{ .region = 1, .kind = .generation_snapshot },
    };
    var granted = try std.DynamicBitSetUnmanaged.initEmpty(a, ports.len);
    defer granted.deinit(a);
    var moved = try std.DynamicBitSetUnmanaged.initEmpty(a, ports.len);
    defer moved.deinit(a);
    moved.set(0);
    var bounds: EffectSummary.AccessBounds = .{ .writable = &granted, .readable = &granted, .linear = &moved };
    var code: InstructionList = .{};
    defer code.deinit(a);
    try code.emit(a, ports[0], .{ .require = true });
    var transported = try EffectSummary.publish(a, &code, &ports);
    defer transported.deinit(a);
    try std.testing.expect(transported.requiresOnlyAccess(bounds));
    const checks = [_]elementary.Instruction.PropertyOperation{
        .{ .target = ports[1], .action = .{ .require = true } },
        .{ .target = ports[2], .other = ports[3], .action = .{ .require_identity = true } },
    };
    for (checks) |check| {
        var checked = try transported.thenInstructions(a, &.{.{
            .operation = .{ .property = check },
            .diagnostic = @enumFromInt(1),
        }});
        defer checked.deinit(a);
        bounds.retains_checks = false;
        try std.testing.expect(!checked.requiresOnlyAccess(bounds));
        bounds.retains_checks = true;
        try std.testing.expect(checked.requiresOnlyAccess(bounds));
    }
}

test "compositional access bounds cover a guarded permission only when the grant is sufficient" {
    const a = std.testing.allocator;
    const ports = [_]Property{
        .{ .region = 0, .kind = .control },
        .{ .region = 1, .kind = .authority },
        .{ .region = 2, .kind = .authority },
    };
    var writable = try std.DynamicBitSetUnmanaged.initEmpty(a, ports.len);
    defer writable.deinit(a);
    const Edge = EffectSummary.FlowEdge;
    for ([_]bool{ false, true }) |other_grant| {
        var arms: [2]EffectSummary = undefined;
        var initialized: usize = 0;
        defer for (arms[0..initialized]) |*arm| arm.deinit(a);
        for (&arms, 0..) |*arm, i| {
            var block: InstructionList = .{};
            defer block.deinit(a);
            try block.emit(a, ports[0], .{ .require = i == 0 });
            if (i == 0 or other_grant) try block.emit(a, ports[1 + i], .{ .require = true });
            arm.* = try EffectSummary.publishBlock(a, &block, &ports, 0);
            initialized += 1;
        }
        const branches = [_]Edge{ .{ .effect = &arms[0], .target = 1 }, .{ .effect = &arms[1], .target = 1 } };
        var closed = try EffectSummary.closeFlow(a, &ports, &.{ &branches, &.{} }, 0, 1);
        defer closed.deinit(a);
        try std.testing.expectEqual(1, closed.effects.items.len);
        const effect = &closed.effects.items[0];
        writable.unset(1);
        try std.testing.expect(!effect.requiresOnlyAccess(.{ .writable = &writable }));
        writable.set(1);
        try std.testing.expectEqual(!other_grant, effect.requiresOnlyAccess(.{ .writable = &writable }));
    }
}

test "compositional module authority survives calls, deduplication and divergence" {
    const a = std.testing.allocator;
    const Entry = struct {
        grant: Property,

        pub fn load(_: @This(), _: Property) EffectSummary.Value {
            unreachable;
        }

        pub fn allowsModule(self: @This(), permission: Property) bool {
            return std.meta.eql(self.grant, permission);
        }
    };
    const read: Property = .{ .region = 7, .kind = .read_authority };
    const write: Property = .{ .region = 7, .kind = .authority };
    const unrelated: Property = .{ .region = 8, .kind = .read_authority };
    const site: DiagnosticId = @enumFromInt(0);
    var operations: elementary.Instruction.Cursor = .{ .remaining = &.{
        .{ .operation = .{ .require_entry = read }, .diagnostic = site },
    } };
    var access = try EffectSummary.publishInstructions(a, &.{}, &operations);
    defer access.deinit(a);
    var twice = try access.then(a, &access);
    defer twice.deinit(a);
    try std.testing.expect(try access.sameEffect(a, &twice));
    var terminal = try twice.thenInstructions(a, &.{.{ .operation = .stop }});
    defer terminal.deinit(a);
    try std.testing.expectEqualDeep(EffectSummary.Outcome.disabled, terminal.checkEntry(&.{}, Entry{ .grant = read }, 0, null));
    for ([_]Property{ write, unrelated }) |grant| {
        try std.testing.expectEqualDeep(EffectSummary.Outcome{ .failure = site }, terminal.checkEntry(&.{}, Entry{ .grant = grant }, 0, null));
    }
}

test "compositional fixed and stored selections check reaching grants across a call" {
    const a = std.testing.allocator;
    const ports = [_]Property{
        .{ .region = 0, .kind = .generation },
        .{ .region = 0, .kind = .generation_snapshot },
        .{ .region = 0, .kind = .backing_valid },
        .{ .region = 0, .kind = .read_authority },
        .{ .region = 0, .kind = .authority },
        .{ .region = 0, .kind = .occupancy },
        .{ .region = 1, .kind = .reference_origin },
        .{ .region = 1, .kind = .generation_snapshot },
        .{ .region = 1, .kind = .backing_valid },
    };
    const fixed: elementary.ObservationSource = .{ .region = 0, .observation = ports[1] };
    var capture: elementary.Instruction.Cursor = .{ .remaining = &.{
        .{ .operation = .{ .observe = .{ .source = fixed, .destination = 1 } } },
    } };
    var prefix = try EffectSummary.publishInstructions(a, &ports, &capture);
    defer prefix.deinit(a);
    const grant: elementary.Instruction = .{ .operation = .{ .property = .{ .target = ports[4], .action = .{ .set = true } } } };
    var grant_stream: elementary.Instruction.Cursor = .{ .remaining = &.{grant} };
    var completion = try EffectSummary.publishInstructions(a, &.{ports[4]}, &grant_stream);
    defer completion.deinit(a);
    const current: EffectSummary.Value = .{ .generation = .{ .invocation = 0, .name = 1 } };
    const stale: EffectSummary.Value = .{ .generation = .{ .invocation = 0, .name = 2 } };
    for ([_]elementary.ObservationSource{ fixed, .stored(1) }) |source| {
        const validation: elementary.Instruction.ObservationAccess.Validation = .{
            .backing = @enumFromInt(0),
            .temporal = @enumFromInt(1),
        };
        const read: elementary.Instruction = .{ .operation = .{ .access_observation = .{
            .source = source,
            .use = .{ .read = .{ .validation = validation, .authority = @enumFromInt(2), .occupancy = @enumFromInt(4) } },
        } } };
        const write: elementary.Instruction = .{ .operation = .{ .access_observation = .{
            .source = source,
            .use = .{ .write = .{ .validation = validation, .operands = &.{read}, .authority = @enumFromInt(3), .mode = .whole } },
        } } };
        const call: EffectSummary.CallTransition = .{
            .coordinates = &.{4},
            .origins = &.{},
            .input_count = 1,
            .arguments = &.{write},
        };
        var before = try call.apply(a, &prefix, &completion);
        defer before.deinit(a);
        var after_call = call;
        after_call.arguments = &.{};
        after_call.continuation = &.{write};
        var after = try after_call.apply(a, &prefix, &completion);
        defer after.deinit(a);
        for (0..32) |mask| {
            const live = mask & 1 != 0;
            const valid = mask & 2 != 0;
            const readable = mask & 4 != 0;
            const writable = mask & 8 != 0;
            const occupied = mask & 16 != 0;
            const input = [_]EffectSummary.Value{
                current,                  if (valid) current else stale, .{ .boolean = live }, .{ .boolean = readable },
                .{ .boolean = writable }, .{ .boolean = occupied },      .absent_observation,  .absent_observation,
                .{ .boolean = false },
            };
            for ([_]*const EffectSummary{ &before, &after }, [_]bool{ false, true }) |effect, restored| {
                const failure: ?u32 = if (!live) 0 else if (!valid) 1 else if (!readable) 2 else if (!occupied) 4 else if (!writable and !restored) 3 else null;
                const expected: EffectSummary.Outcome = if (failure) |id| .{ .failure = @enumFromInt(id) } else .normal;
                var output: [ports.len]EffectSummary.Value = undefined;
                try std.testing.expectEqualDeep(expected, try effect.executeChecked(a, &.{ 0, 0, 0, 0, 0, 0, 1, 1, 1 }, &input, &output, 1));
                if (failure == null) try std.testing.expect(output[4].boolean and output[5].boolean);
            }
        }
    }
}

test "compositional binding withholds a view's write grant without modifying the place" {
    const a = std.testing.allocator;
    const grant: Property = .{ .region = 0, .kind = .authority };
    const read: Property = .{ .region = 0, .kind = .read_authority };
    const ports = [_]Property{ grant, read };
    var caller = try EffectSummary.publishIdentity(a, &ports);
    defer caller.deinit(a);
    const denied: DiagnosticId = @enumFromInt(0);
    for ([_]Property{ read, grant }) |demand| {
        var stream: elementary.Instruction.Cursor = .{ .remaining = &.{.{
            .operation = .{ .property = .{ .target = demand, .action = .{ .require = true } } },
            .diagnostic = denied,
        }} };
        var body = try EffectSummary.publishInstructions(a, &ports, &stream);
        defer body.deinit(a);
        for ([_]bool{ false, true }) |mutable| {
            const call: EffectSummary.CallTransition = .{
                .coordinates = &.{ if (mutable) 0 else EffectSummary.absent_input, 1 },
                .origins = &.{},
                .input_count = ports.len,
            };
            var result = try call.apply(a, &caller, &body);
            defer result.deinit(a);
            for (0..4) |flags| {
                const writable = flags & 1 != 0;
                const readable = flags & 2 != 0;
                const input = [_]EffectSummary.Value{ .{ .boolean = writable }, .{ .boolean = readable } };
                var output: [ports.len]EffectSummary.Value = undefined;
                const permitted = if (demand.kind == .authority) mutable and writable else readable;
                const expected: EffectSummary.Outcome = if (permitted) .normal else .{ .failure = denied };
                try std.testing.expectEqualDeep(expected, try result.executeChecked(a, &.{ 0, 0 }, &input, &output, 1));
                if (permitted) try std.testing.expectEqualDeep(input, output);
            }
        }
    }
}

test "compositional execution loan restores only the matching mode and receipt and preserves temporal state" {
    const a = std.testing.allocator;
    const I = elementary.Instruction;
    const task: Property = .{ .region = 1, .kind = .execution_receipt };
    const other: Property = .{ .region = 2, .kind = .execution_receipt };
    const ports = [_]Property{
        task,                                  other,
        .{ .region = 0, .kind = .authority },  .{ .region = 0, .kind = .read_authority },
        .{ .region = 0, .kind = .generation }, .{ .region = 0, .kind = .occupancy },
    };
    const denied: DiagnosticId = @enumFromInt(0);
    for (std.enums.values(I.LoanMode)) |mode| {
        const start = [_]I{
            .{ .operation = .{ .property = .{ .target = task, .action = .fresh } }, .diagnostic = denied },
            .{ .operation = .{ .property = .{ .target = other, .action = .fresh } }, .diagnostic = denied },
            try I.executionLoan(mode, 0, task, .completed, .lend, denied),
        };
        var begin: I.Cursor = .{ .remaining = &start };
        var lent = try EffectSummary.publishInstructions(a, &ports, &begin);
        defer lent.deinit(a);
        const V = EffectSummary.Value;
        const mapping = [_]u32{ 1, 2, 0, 0, 0, 0 };
        var input = [_]V{ .absent_receipt, .absent_receipt, .{ .boolean = true }, .{ .boolean = true }, .{ .generation = .{ .invocation = 0, .name = 7 } }, .{ .boolean = false } };
        var output: [ports.len]V = undefined;
        try std.testing.expectEqualDeep(EffectSummary.Outcome.normal, try lent.executeChecked(a, &mapping, &input, &output, 1));
        try std.testing.expect(!output[2].boolean and output[3].boolean == (mode == .read));
        const held = lent.nodes.items[@intFromEnum(lent.outputs.items[2])].suspended;
        try std.testing.expectEqual(lent.outputs.items[0], held.parts[1]);
        const enter = try I.executionLoan(mode, 0, task, .completed, .enter_worker, denied);
        var worker = try lent.thenInstructions(a, &.{enter});
        defer worker.deinit(a);
        try std.testing.expect(try worker.executeChecked(a, &mapping, &input, &output, 1) == .normal);
        try std.testing.expect(output[3].boolean);
        try std.testing.expectEqual(mode == .exclusive, output[2].boolean);
        for (std.enums.values(I.LoanMode)) |restore_mode| {
            for ([_]Property{ task, other }, 0..) |token, index| {
                const finish = [_]I{
                    try I.executionLoan(restore_mode, 0, token, .completed, .require, denied),
                    I.releaseLoan(token, .completed),
                    .{ .operation = .{ .property = .{ .target = token, .action = .consume_receipt } }, .diagnostic = denied },
                };
                var end: I.Cursor = .{ .remaining = &finish };
                var restore = try EffectSummary.publishInstructions(a, &ports, &end);
                defer restore.deinit(a);
                var joined = try lent.then(a, &restore);
                defer joined.deinit(a);
                for (0..4) |flags| {
                    input[2].boolean = flags & 1 != 0;
                    input[3].boolean = flags & 2 != 0;
                    const allowed = mode == restore_mode and index == 0 and (flags == 3 or (mode == .read and flags == 2));
                    const expected: EffectSummary.Outcome = if (allowed) .normal else .{ .failure = denied };
                    try std.testing.expectEqualDeep(expected, try joined.executeChecked(a, &mapping, &input, &output, 1));
                    if (allowed) {
                        try std.testing.expectEqualDeep(input[2..].*, output[2..].*);
                        try std.testing.expect(output[0] == .absent_receipt);
                        var repeated = try joined.then(a, &restore);
                        defer repeated.deinit(a);
                        try std.testing.expectEqualDeep(EffectSummary.Outcome{ .failure = denied }, try repeated.executeChecked(a, &mapping, &input, &output, 1));
                    }
                }
            }
        }
    }
}

test "compositional exclusive loan cannot escape a retired frame through its receipt" {
    const a = std.testing.allocator;
    const I = elementary.Instruction;
    const task: Property = .{ .region = 0, .kind = .execution_receipt };
    const place = Property.lexicalRegion(0);
    const ports = [_]Property{
        task,
        .{ .region = place, .kind = .authority },
        .{ .region = place, .kind = .read_authority },
    };
    const denied: DiagnosticId = @enumFromInt(0);
    try std.testing.expectError(error.InvalidProperty, I.executionLoan(.exclusive, place, .{ .region = 0, .kind = .acquisition_receipt }, .completed, .require, denied));
    const start = [_]I{
        .{ .operation = .{ .property = .{ .target = ports[1], .action = .{ .set = true } } } },
        .{ .operation = .{ .property = .{ .target = ports[2], .action = .{ .set = true } } } },
        try I.executionLoan(.exclusive, place, task, .completed, .lend, denied),
    };
    var flow: EffectSummary.Closure = .{};
    defer flow.deinit(a);
    try flow.effects.ensureUnusedCapacity(a, 1);
    var begin: I.Cursor = .{ .remaining = &start };
    flow.effects.appendAssumeCapacity(try EffectSummary.publishInstructions(a, &ports, &begin));
    try std.testing.expectError(error.OutstandingExecution, flow.projectBoundary(a, ports[0..1], 1, &.{}));
    const end = [_]I{
        try I.executionLoan(.exclusive, place, task, .completed, .require, denied),
        I.releaseLoan(task, .completed),
        .{ .operation = .{ .property = .{ .target = task, .action = .consume_receipt } }, .diagnostic = denied },
    };
    var finish: I.Cursor = .{ .remaining = &end };
    var complete = try EffectSummary.publishInstructions(a, &ports, &finish);
    defer complete.deinit(a);
    var closed = try flow.then(a, &.{&complete});
    defer closed.deinit(a);
    var published = try closed.projectBoundary(a, ports[0..1], 1, &.{});
    defer published.deinit(a);
    try std.testing.expect(published.effects.items[0].exitHasNoReceipt(0));
}

test "execution receipt keeps its worker across calls and cannot be retargeted" {
    const allocator = std.testing.allocator;
    const receipt: Property = .{ .region = 0, .kind = .execution_receipt };
    const ports = [_]Property{receipt};
    const diagnostic: DiagnosticId = @enumFromInt(0);
    var instructions: elementary.Instruction.Cursor = .{ .remaining = &.{.{
        .operation = .{ .property = .{ .target = receipt, .action = .fresh } },
        .diagnostic = diagnostic,
    }} };
    var template = try EffectSummary.publishInstructions(allocator, &ports, &instructions);
    defer template.deinit(allocator);
    var call: EffectSummary.CallBinding = .{ .input_count = 0, .diagnostic = diagnostic, .worker = @enumFromInt(1) };
    var first = try template.composeBoundPorts(allocator, &ports, &.{0}, null, null, call);
    defer first.deinit(allocator);
    call.worker = @enumFromInt(2);
    var second = try template.composeBoundPorts(allocator, &ports, &.{0}, null, null, call);
    defer second.deinit(allocator);
    try std.testing.expect(!try first.refinesContract(allocator, &second, &.{}));
    try std.testing.expectError(error.InvalidInterface, first.composeBoundPorts(allocator, &ports, &.{0}, null, null, call));
    var forwarded = try first.composeCall(allocator, &ports, &.{0}, null, null, 0, diagnostic);
    defer forwarded.deinit(allocator);
    var output: [1]EffectSummary.Value = undefined;
    try std.testing.expectEqual(.normal, try forwarded.executeChecked(allocator, &.{0}, &.{.absent_receipt}, &output, 1));
    try std.testing.expectEqual(@as(FunctionId, @enumFromInt(1)), output[0].acquisition_receipt.worker.?);
}

test "compositional custody rejects overwrites at construction and repeated call exits" {
    const a = std.testing.allocator;
    const token: Property = .{ .kind = .value_custody, .region = 0 };
    const ports = [_]Property{token};
    const vacant = [_]EffectSummary.Value{.{ .custody = null }};
    const live = [_]EffectSummary.Value{.{ .custody = 42 }};
    var output: [1]EffectSummary.Value = undefined;
    var create: InstructionList = .{};
    defer create.deinit(a);
    try create.emit(a, token, .acquire_custody);
    var direct = try EffectSummary.publish(a, &create, &ports);
    defer direct.deinit(a);
    try std.testing.expect(try direct.executeChecked(a, &.{0}, &live, &output, 1) == .failure);

    // The function's private result slot is vacant. Its caller's slot
    // need not be, even if the previous iteration used the same producer.
    var frame: InstructionList = .{};
    defer frame.deinit(a);
    try frame.emit(a, token, .clear_custody);
    var empty = try EffectSummary.publish(a, &frame, &ports);
    defer empty.deinit(a);
    var producer = try empty.then(a, &direct);
    defer producer.deinit(a);
    const diagnostic: DiagnosticId = @enumFromInt(17);
    var call = try producer.composeCall(a, &ports, &.{0}, null, null, 0, diagnostic);
    defer call.deinit(a);
    try std.testing.expectEqual(.normal, try call.executeChecked(a, &.{0}, &vacant, &output, 1));
    try std.testing.expect(output[0].custody != null);
    var repeated = try call.then(a, &call);
    defer repeated.deinit(a);
    try std.testing.expectEqualDeep(EffectSummary.Outcome{ .failure = diagnostic }, try repeated.executeChecked(a, &.{0}, &vacant, &output, 1));
    var cycle = try call.repeatForever(a);
    defer cycle.deinit(a);
    try std.testing.expectEqualDeep(EffectSummary.Outcome{ .failure = diagnostic }, try cycle.executeChecked(a, &.{0}, &vacant, &output, 1));

    const result: Property = .{ .kind = .value_custody, .region = 1 };
    // Two instances from one producer remain distinct. Extracting one
    // must not make it legal to project away the remaining obligation.
    const members = [_]Property{ token, result };
    var one = try producer.composeCall(a, &members, &.{0}, null, null, 0, diagnostic);
    defer one.deinit(a);
    var two = try producer.composeCall(a, &members, &.{1}, &one, null, 0, diagnostic);
    defer two.deinit(a);
    var take: InstructionList = .{};
    defer take.deinit(a);
    const extracted: Property = .{ .kind = .value_custody, .region = 2 };
    try take.emitFrom(a, extracted, token, .move_linear);
    var transfer = try EffectSummary.publish(a, &take, &.{ extracted, token, result });
    defer transfer.deinit(a);
    var populated = try two.composeBound(a, transfer.ports, &.{ 1, 2 }, null, null);
    defer populated.deinit(a);
    var partial = try populated.then(a, &transfer);
    defer partial.deinit(a);
    try std.testing.expect(try partial.exitProvesFreshCustody(a, 0, null));
    try std.testing.expect(try partial.exitProvesVacantCustody(a, 1, null));
    try std.testing.expect(try partial.exitProvesFreshCustody(a, 2, null));
    try std.testing.expectError(error.OutstandingCustody, partial.checkLocalProjection(a, 1, &.{ 0, EffectSummary.discarded_result, EffectSummary.discarded_result }, .{}));

    frame.operations.clearRetainingCapacity();
    try frame.emit(a, result, .clear_custody);
    try frame.emitFrom(a, result, token, .move_linear);
    var moved = try EffectSummary.publish(a, &frame, &.{ token, result });
    defer moved.deinit(a);
    var restored = try moved.composeCall(a, &ports, &.{ 0, 0 }, null, null, 1, diagnostic);
    defer restored.deinit(a);
    try std.testing.expectEqual(.normal, try restored.executeChecked(a, &.{0}, &live, &output, 1));
    try std.testing.expectEqualDeep(live, output);
}

test "sparse compositional graph factors nested custody decisions before another transfer" {
    const a = std.testing.allocator;
    const ports = [_]Property{
        .{ .kind = .control, .region = 0 },
        .{ .kind = .control, .region = 1 },
        .{ .kind = .value_custody, .region = 2 },
        .{ .kind = .value_custody, .region = 3 },
        .{ .kind = .value_custody, .region = 4 },
        .{ .kind = .value_custody, .region = 5 },
        .{ .kind = .value_custody, .region = 6 },
    };
    var closure: EffectSummary.Closure = .{};
    defer closure.deinit(a);
    try closure.effects.ensureTotalCapacity(a, 4);
    // Interleave siblings. Each leaf extracts a different member.
    for (0..4) |member| {
        var block: InstructionList = .{};
        defer block.deinit(a);
        for (0..2) |bit| {
            try block.emit(a, ports[bit], .{ .require = member & (@as(usize, 1) << @intCast(bit)) != 0 });
            block.operations.items[bit].diagnostic = null;
        }
        try block.emit(a, ports[2 + member], .{ .require_available = true });
        block.operations.items[2].diagnostic = @enumFromInt(8);
        try block.emitFrom(a, ports[6], ports[2 + member], .move_linear);
        block.operations.items[3].diagnostic = @enumFromInt(member);
        closure.effects.appendAssumeCapacity(try EffectSummary.publish(a, &block, &ports));
    }
    try closure.reduceAlternatives(a);
    try std.testing.expectEqual(@as(usize, 1), closure.effects.items.len);
    const combined = &closure.effects.items[0];
    var repeated = try combined.then(a, combined);
    defer repeated.deinit(a);
    const vacant: EffectSummary.Value = .{ .custody = null };
    for (0..4) |member| {
        var input = [_]EffectSummary.Value{
            .{ .boolean = member & 1 != 0 }, .{ .boolean = member & 2 != 0 },
            .{ .custody = 10 },              .{ .custody = 11 },
            .{ .custody = 12 },              .{ .custody = 13 },
            vacant,
        };
        var output: [ports.len]EffectSummary.Value = undefined;
        const mapping = [_]u32{ 0, 1, 2, 3, 4, 5, 6 };
        try std.testing.expectEqual(.normal, try combined.executeChecked(a, &mapping, &input, &output, 1));
        var expected = input;
        std.mem.swap(EffectSummary.Value, &expected[2 + member], &expected[6]);
        try std.testing.expectEqualDeep(expected, output);
        const failure = EffectSummary.Outcome{ .failure = @enumFromInt(member) };
        const missing = EffectSummary.Outcome{ .failure = @enumFromInt(8) };
        try std.testing.expectEqualDeep(missing, try repeated.executeChecked(a, &mapping, &input, &output, 1));
        for (0..4) |empty| {
            const saved = input[2 + empty];
            input[2 + empty] = vacant;
            try std.testing.expectEqualDeep(if (empty == member) missing else EffectSummary.Outcome.normal, try combined.executeChecked(a, &mapping, &input, &output, 1));
            input[2 + empty] = saved;
        }
        input[6] = .{ .custody = 99 };
        try std.testing.expectEqualDeep(failure, try combined.executeChecked(a, &mapping, &input, &output, 1));
    }
}

test "sparse compositional graph factors destruction without losing the selected claim" {
    const a = std.testing.allocator;
    const ports = [_]Property{
        .{ .kind = .control, .region = 0 },
        .{ .kind = .custody, .region = 1 },
        .{ .kind = .custody, .region = 2 },
    };
    var closure: EffectSummary.Closure = .{};
    defer closure.deinit(a);
    try closure.effects.ensureTotalCapacity(a, 2);
    for ([_]bool{ false, true }, ports[1..]) |choice, token| {
        var block: InstructionList = .{};
        defer block.deinit(a);
        try block.emit(a, ports[0], .{ .require = choice });
        try block.operations.append(a, .{ .operation = .{ .property = .{ .target = token, .action = .destroy_custody } }, .diagnostic = @enumFromInt(1) });
        closure.effects.appendAssumeCapacity(try EffectSummary.publishBlock(a, &block, &ports, 0));
    }
    try closure.reduceAlternatives(a);
    try std.testing.expectEqual(1, closure.effects.items.len);
    const effect = &closure.effects.items[0];
    try std.testing.expectEqual(1, effect.checks.items.len);
    try std.testing.expect(effect.checks.items[0].use == .destroy);
    for ([_]bool{ false, true }) |choice| {
        var decisions: EffectSummary.BoundView.Decisions = .{};
        defer decisions.deinit(a);
        const binding = [_]u32{ EffectSummary.literalControlBinding(choice), 1, 0 };
        const view: EffectSummary.BoundView = .{ .effect = effect, .binding = &binding, .ports = ports[1..], .decisions = &decisions };
        try std.testing.expectEqualDeep(@as(?Property, if (choice) ports[1] else ports[2]), try view.custodyOrigin(a, .{ .destruction = 0 }));
        var bound = try effect.rebind(a, ports[1..], &binding);
        defer bound.deinit(a);
        const live = EffectSummary.Value{ .custody = 42 };
        const empty = EffectSummary.Value{ .custody = null };
        var output: [2]EffectSummary.Value = undefined;
        for ([_]bool{ false, true }) |first_live| {
            const input = if (first_live) [_]EffectSummary.Value{ live, empty } else [_]EffectSummary.Value{ empty, live };
            const outcome = try bound.executeChecked(a, &.{ 1, 2 }, &input, &output, 1);
            if (choice == first_live) {
                try std.testing.expectEqual(.normal, outcome);
                try std.testing.expectEqualDeep([_]EffectSummary.Value{ empty, empty }, output);
            } else try std.testing.expect(outcome == .failure);
        }
    }
}
test "compositional release resolves only the matching suspension on the lender side" {
    const a = std.testing.allocator;
    const I = elementary.Instruction;
    const V = EffectSummary.Value;
    const task: Property = .{ .region = 0, .kind = .execution_receipt };
    const source = Property.lexicalRegion(0);
    const capture = Property.lexicalRegion(1);
    const ports = [_]Property{
        task,                                        .{ .region = 1, .kind = .execution_receipt },
        .{ .region = source, .kind = .authority },   .{ .region = source, .kind = .read_authority },
        .{ .region = capture, .kind = .authority },  .{ .region = capture, .kind = .read_authority },
        .{ .region = capture, .kind = .generation }, .{ .region = capture, .kind = .occupancy },
    };
    const denied: DiagnosticId = @enumFromInt(0);
    const start = [_]I{
        .{ .operation = .{ .property = .{ .target = task, .action = .fresh } }, .diagnostic = denied },
        .{ .operation = .{ .property = .{ .target = ports[1], .action = .fresh } }, .diagnostic = denied },
        try I.executionLoan(.read, source, task, .copied, .lend, denied),
        try I.executionLoan(.exclusive, capture, task, .completed, .lend, denied),
    };
    var stream: I.Cursor = .{ .remaining = &start };
    var lent = try EffectSummary.publishInstructions(a, &ports, &stream);
    defer lent.deinit(a);

    // Proving entitlement to an anchor cannot bypass a loan of its data.
    var unauthorized = try lent.thenInstructions(a, &.{.{
        .operation = .{ .property = .{ .target = ports[4], .action = .authorize } },
        .diagnostic = denied,
    }});
    defer unauthorized.deinit(a);
    try std.testing.expect(!unauthorized.has_normal_exit);

    // Neither helper knows which places the opaque carrier keeps suspended.
    var copy: I.Cursor = .{ .remaining = &.{I.releaseLoan(task, .copied)} };
    var copied = try EffectSummary.publishInstructions(a, &.{task}, &copy);
    defer copied.deinit(a);
    var finish: I.Cursor = .{ .remaining = &.{
        I.releaseLoan(task, .completed),
        .{ .operation = .{ .property = .{ .target = task, .action = .consume_receipt } }, .diagnostic = denied },
    } };
    var completed = try EffectSummary.publishInstructions(a, &.{task}, &finish);
    defer completed.deinit(a);
    var accepted = try lent.thenBound(a, &copied, &.{0});
    defer accepted.deinit(a);
    var wrong = try accepted.thenBound(a, &completed, &.{1});
    defer wrong.deinit(a);
    var ended = try accepted.thenBound(a, &completed, &.{0});
    defer ended.deinit(a);
    var refused = try copied.then(a, &completed);
    defer refused.deinit(a);
    var direct = try lent.thenBound(a, &refused, &.{0});
    defer direct.deinit(a);
    const mapping = [_]u32{ 0, 1, 2, 2, 3, 3, 3, 3 };
    var input = [_]V{ .absent_receipt, .absent_receipt, .{ .boolean = true }, .{ .boolean = true }, .{ .boolean = true }, .{ .boolean = true }, .{ .generation = .{ .invocation = 0, .name = 7 } }, .{ .boolean = false } };
    var output: [ports.len]V = undefined;
    for ([_]bool{ false, true }) |occupied| {
        input[7].boolean = occupied;
        for ([_]*const EffectSummary{ &accepted, &wrong, &ended, &direct }, 0..) |after, index| {
            try std.testing.expect(try after.executeChecked(a, &mapping, &input, &output, 1) == .normal);
            try std.testing.expectEqualDeep(input[2..4], output[2..4]);
            if (index >= 2) {
                try std.testing.expectEqualDeep(input[4..], output[4..]);
                try std.testing.expect(output[0] == .absent_receipt);
            } else {
                const held = after.nodes.items[@intFromEnum(after.outputs.items[4])].suspended;
                try std.testing.expectEqual(after.outputs.items[0], held.parts[1]);
                try std.testing.expect(!output[4].boolean and !output[5].boolean);
            }
            for (after.checks.items) |root| try std.testing.expect(root.use.suspension() == null);
        }
    }
}

test "compositional release removes exactly one reader and never creates authority" {
    const a = std.testing.allocator;
    const I = elementary.Instruction;
    const V = EffectSummary.Value;
    const ports = [_]Property{
        .{ .kind = .execution_receipt, .region = 1 },
        .{ .kind = .execution_receipt, .region = 2 },
        .{ .kind = .authority, .region = 0 },
        .{ .kind = .read_authority, .region = 0 },
    };
    const denied: DiagnosticId = @enumFromInt(0);
    var loans: I.Cursor = .{ .remaining = &.{
        .{ .operation = .{ .property = .{ .target = ports[0], .action = .fresh } }, .diagnostic = denied },
        .{ .operation = .{ .property = .{ .target = ports[1], .action = .fresh } }, .diagnostic = denied },
        try I.executionLoan(.read, 0, ports[0], .completed, .lend, denied),
        try I.executionLoan(.read, 0, ports[1], .completed, .lend, denied),
    } };
    var both = try EffectSummary.publishInstructions(a, &ports, &loans);
    defer both.deinit(a);
    try std.testing.expect(try both.onlySuspendsWrite(a, 2));
    var finish: I.Cursor = .{ .remaining = &.{
        I.releaseLoan(ports[0], .completed),
        .{ .operation = .{ .property = .{ .target = ports[0], .action = .consume_receipt } }, .diagnostic = denied },
    } };
    var complete = try EffectSummary.publishInstructions(a, ports[0..1], &finish);
    defer complete.deinit(a);
    for ([_]u32{ 0, 1 }) |first| {
        var one = try both.thenBound(a, &complete, &.{first});
        defer one.deinit(a);
        var none = try one.thenBound(a, &complete, &.{1 - first});
        defer none.deinit(a);
        // An independent revocation cannot be undone by completion.
        var revoked = try one.thenInstructions(a, &.{.{ .operation = .{ .property = .{ .target = ports[2], .action = .{ .set = false } } } }});
        defer revoked.deinit(a);
        var finished = try revoked.thenBound(a, &complete, &.{1 - first});
        defer finished.deinit(a);
        for ([_]bool{ false, true }) |writable| {
            const entry = [_]V{ .absent_receipt, .absent_receipt, .{ .boolean = writable }, .{ .boolean = true } };
            var exit: [ports.len]V = undefined;
            for ([_]*const EffectSummary{ &both, &one, &none, &finished }, 0..) |effect, index| {
                try std.testing.expect(try effect.executeChecked(a, &.{ 1, 2, 0, 0 }, &entry, &exit, 1) == .normal);
                try std.testing.expectEqual(index == 2 and writable, exit[2].boolean);
                try std.testing.expect(exit[3].boolean);
            }
        }
        for (none.nodes.items) |node| try std.testing.expect(node != .suspended and node != .fresh_receipt);
    }
}

test "compositional stream applies a return before the next use in any grouping" {
    const a = std.testing.allocator;
    const I = elementary.Instruction;
    const denied: DiagnosticId = @enumFromInt(0);
    const read_denied: DiagnosticId = @enumFromInt(1);
    const task: Property = .{ .region = 1, .kind = .execution_receipt };
    const ports = [_]Property{
        task,
        .{ .region = 0, .kind = .authority },
        .{ .region = 0, .kind = .read_authority },
        .{ .region = 0, .kind = .generation },
        .{ .region = 0, .kind = .backing_valid },
        .{ .region = 0, .kind = .occupancy },
    };
    const start = [_]I{
        .{ .operation = .{ .property = .{ .target = task, .action = .fresh } }, .diagnostic = denied },
        try I.executionLoan(.exclusive, 0, task, .completed, .lend, denied),
    };
    const release: I = I.releaseLoan(task, .completed);
    const consume: I = .{ .operation = .{ .property = .{ .target = task, .action = .consume_receipt } }, .diagnostic = denied };
    const read: I = .{ .operation = .{ .access_observation = .{
        .source = .{ .region = 0, .observation = ports[3] },
        .use = .{ .read = .{ .validation = .{ .backing = denied, .temporal = denied }, .authority = read_denied, .occupancy = denied } },
    } } };
    const input = [_]EffectSummary.Value{
        .absent_receipt,                                    .{ .boolean = true }, .{ .boolean = true },
        .{ .generation = .{ .invocation = 0, .name = 7 } }, .{ .boolean = true }, .{ .boolean = true },
    };
    const mapping = [_]u32{ 1, 0, 0, 0, 0, 0 };
    const copied = I.releaseLoan(task, .copied);
    const stop: I = .{ .operation = .stop };
    for ([_]bool{ false, true }) |early| {
        // Returning the packet alone cannot release a borrowed capture.
        const actions = start ++ (if (early) [_]I{ copied, read, release, consume, stop } else [_]I{ copied, release, consume, read, stop });
        for ([_]bool{ false, true }) |terminal| {
            const operations = actions[0 .. actions.len - @intFromBool(!terminal)];
            const expected: EffectSummary.Outcome = if (early) .{ .failure = read_denied } else if (terminal) .disabled else .normal;
            for (0..operations.len + 1) |split| {
                var left: I.Cursor = .{ .remaining = operations[0..split] };
                var prefix = try EffectSummary.publishInstructions(a, &ports, &left);
                defer prefix.deinit(a);
                var right: I.Cursor = .{ .remaining = operations[split..] };
                var suffix = try EffectSummary.publishInstructions(a, &ports, &right);
                defer suffix.deinit(a);
                var stitched = try prefix.then(a, &suffix);
                defer stitched.deinit(a);
                var connected = try prefix.thenInstructions(a, operations[split..]);
                defer connected.deinit(a);
                const call: EffectSummary.CallTransition = .{
                    .input_count = ports.len,
                    .coordinates = &.{ 0, 1, 2, 3, 4, 5 },
                    .origins = &.{},
                    .arguments = operations[0..split],
                };
                var identity = try EffectSummary.publishIdentity(a, &ports);
                defer identity.deinit(a);
                var active = try call.apply(a, &identity, &suffix);
                defer active.deinit(a);
                for ([_]*const EffectSummary{ &stitched, &connected, &active }) |effect| {
                    var output: [ports.len]EffectSummary.Value = undefined;
                    try std.testing.expectEqualDeep(expected, try effect.executeChecked(a, &mapping, &input, &output, 1));
                    if (expected == .normal) try std.testing.expectEqualDeep(input, output);
                }
            }
        }
    }
}

test "compositional active path observes argument versions and retains failures across a later alias" {
    const a = std.testing.allocator;
    const S = EffectSummary;
    const I = elementary.Instruction;
    const ports = [_]Property{
        .{ .region = 0, .kind = .generation },
        .{ .region = 1, .kind = .generation },
        .{ .region = 2, .kind = .generation_snapshot },
    };
    const renew: I = .{ .operation = .{ .property = .{ .target = ports[0], .action = .fresh } } };
    var cursor: I.Cursor = .{ .remaining = &.{renew} };
    var callee = try S.publishInstructions(a, ports[0..1], &cursor);
    defer callee.deinit(a);
    const stale: DiagnosticId = @enumFromInt(31);
    const save: I = .{ .operation = .{ .property = .{ .target = ports[2], .source = ports[0], .action = .copy } } };
    const read: I = .{ .operation = .{ .property = .{
        .target = ports[2],
        .other = ports[0],
        .action = .{ .require_identity = true },
    } }, .diagnostic = stale };
    const call: S.CallTransition = .{
        .arguments = &.{save},
        .coordinates = &.{1},
        .origins = &.{},
        .input_count = 1,
        .continuation = &.{read},
    };
    var idle = try S.publishIdentity(a, &ports);
    defer idle.deinit(a);
    var first = try idle.thenInstructions(a, &.{renew});
    defer first.deinit(a);
    var checked = try call.apply(a, &first, &callee);
    defer checked.deinit(a);
    const old: S.Value = .{ .generation = .{ .invocation = 0, .name = 7 } };
    const other: S.Value = .{ .generation = .{ .invocation = 0, .name = 8 } };
    for ([_]bool{ false, true }) |terminal| {
        const last = [_]I{ renew, save, .{ .operation = .stop } };
        const suffix = last[0 .. last.len - @intFromBool(!terminal)];
        const flow = [_][]const S.FlowEdge{
            &.{.{ .target = 1, .accesses = &.{renew} }},
            &.{.{ .target = 2, .call_transition = call, .effect = &callee }},
            &.{.{ .target = 3, .accesses = suffix }},
            &.{},
        };
        var closed = try S.closeFlow(a, &ports, &flow, 0, 3);
        defer closed.deinit(a);
        try std.testing.expectEqual(1, closed.effects.items.len);
        const active = &closed.effects.items[0];
        var separate = try checked.thenInstructions(a, suffix);
        defer separate.deinit(a);
        try std.testing.expect(try separate.sameEffect(a, active));
        for ([_]bool{ false, true }) |alias| {
            const mapping = [_]u32{ 0, @intFromBool(!alias), 2 };
            const input = [_]S.Value{ old, if (alias) old else other, old };
            var output: [3]S.Value = undefined;
            const expected: S.Outcome = if (alias) .{ .failure = stale } else if (terminal) .disabled else .normal;
            try std.testing.expectEqualDeep(expected, try active.executeChecked(a, &mapping, &input, &output, 1));
            if (expected == .normal) {
                try std.testing.expectEqualDeep(output[0], output[2]);
                try std.testing.expect(!std.meta.eql(output[0], output[1]));
                try std.testing.expect(!std.meta.eql(output[1], other));
            }
        }
    }
}

test "compositional active path keeps the producer index across instruction groups and calls" {
    const a = std.testing.allocator;
    const S = EffectSummary;
    const I = elementary.Instruction;
    var ports: [256]Property = undefined;
    for (&ports, 0..) |*p, i| p.* = .{ .region = @intCast(i), .kind = .local_control };
    var incoming = try S.publishIdentity(a, &ports);
    defer incoming.deinit(a);
    var builder = try S.Builder.open(a, &incoming);
    defer builder.deinit(a);
    const before = builder.effect.nodes.items.len;
    for (0..64) |i| {
        try builder.instructionsFrom(a, &.{.{ .operation = .{ .property = .{
            .target = ports[i],
            .action = .{ .set = i % 2 == 0 },
        } } }});
    }
    try std.testing.expectEqual(before, builder.effect.nodes.items.len);
    try std.testing.expectEqual(0, builder.effect.outputs.items.len);
    const untouched = builder.previous.items[200];
    const copy: I = .{ .operation = .{ .property = .{ .target = ports[1], .source = ports[0], .action = .copy } } };
    var cursor: I.Cursor = .{ .remaining = &.{copy} };
    var callee = try S.publishInstructions(a, ports[0..2], &cursor);
    defer callee.deinit(a);
    const call: S.CallTransition = .{ .input_count = 2, .origins = &.{}, .coordinates = &.{ 2, 65 } };
    try call.extend(a, &builder, &callee, &.{});
    try std.testing.expectEqual(untouched, builder.effect.outputs.items[200]);
    try std.testing.expectEqual(S.Id.yes, builder.effect.outputs.items[65]);
    try std.testing.expect(builder.effect.nodes.items.len <= before + callee.nodes.items.len);
    try std.testing.expect(builder.mirrored);
    // The next call reads the new value. The pre-call version still
    // names the old output, even after switching buffers twice.
    var forward = call;
    forward.coordinates = &.{ 65, 66 };
    try forward.extend(a, &builder, &callee, &.{});
    try std.testing.expectEqual(S.Id.yes, builder.effect.outputs.items[66]);
    try std.testing.expectEqual(incoming.outputs.items[66], builder.previous.items[66]);
    try std.testing.expectEqual(untouched, builder.effect.outputs.items[200]);
    // A check can simplify a port even without an explicit assignment.
    try builder.instructionsFrom(a, &.{
        .{ .operation = .{ .property = .{ .target = ports[65], .action = .{ .set = false } } } },
        .{ .operation = .{ .property = .{ .target = ports[200], .action = .{ .require = true } } }, .diagnostic = @enumFromInt(1) },
    });
    var result = try builder.freeze(a);
    defer result.deinit(a);
    try std.testing.expectEqual(ports.len - 66 + 2, result.nodes.items.len);
    try std.testing.expectEqual(S.Id.no, result.outputs.items[65]);
    try std.testing.expectEqual(S.Id.yes, result.outputs.items[66]);
    try std.testing.expectEqual(S.Id.yes, result.outputs.items[200]);
    try std.testing.expectEqual(1, result.checks.items.len);
    try std.testing.expect(incoming.identity and incoming.outputs.items[65] != .yes);
}

test "compositional active path compacts renewed generations without recycling a live snapshot" {
    const a = std.testing.allocator;
    const S = EffectSummary;
    const I = elementary.Instruction;
    const place = Property.lexicalRegion(0);
    const ports = [_]Property{
        .{ .region = place, .kind = .generation },
        .{ .region = 1, .kind = .generation_snapshot },
    };
    const renew: I = .{ .operation = .{ .property = .{ .target = ports[0], .action = .fresh } } };
    const keep: I = .{ .operation = .{ .property = .{ .target = ports[1], .source = ports[0], .action = .copy } } };
    const saved = [_]I{ renew, keep };
    const later = [_]I{renew};
    var steps: [1025]S.FlowEdge = undefined;
    var edges: [steps.len + 1][]const S.FlowEdge = undefined;
    for (&steps, 0..) |*step, i| {
        step.* = .{ .target = i + 1, .accesses = if (i == 0) &saved else &later };
        edges[i] = step[0..1];
    }
    edges[steps.len] = &.{};
    var paths = try S.closeFlow(a, &ports, &edges, 0, steps.len);
    defer paths.deinit(a);
    const result = &paths.effects.items[0];
    try std.testing.expectEqual(4, result.nodes.items.len);
    var operations: I.Cursor = .{ .remaining = &.{ renew, keep, renew } };
    var short = try S.publishInstructions(a, &ports, &operations);
    defer short.deinit(a);
    try std.testing.expect(try short.sameEffect(a, result));
    const stale: DiagnosticId = @enumFromInt(31);
    var checked = try result.thenInstructions(a, &.{.{
        .operation = .{ .property = .{ .target = ports[1], .other = ports[0], .action = .{ .require_identity = true } } },
        .diagnostic = stale,
    }});
    defer checked.deinit(a);
    try std.testing.expect(!checked.has_normal_exit);
    try std.testing.expectEqual(stale, checked.checks.items[0].origin.?);
}

test "compositional active path protects both endpoints of a move from a retained population" {
    const a = std.testing.allocator;
    const S = EffectSummary;
    const ports = [_]Property{
        .{ .region = 1, .kind = .value_custody },
        .{ .region = 2, .kind = .value_custody },
        .{ .region = Property.fieldRegion(0, true), .kind = .value_custody },
        .{ .region = 3, .kind = .local_control },
    };
    var incoming = try S.publishIdentity(a, &ports);
    defer incoming.deinit(a);
    const retained: DiagnosticId = @enumFromInt(17);
    const frame: S.LifetimeFrame = .{ .ranges = &.{.{ .first = 3, .active = 3, .open = true }}, .diagnostic = retained };
    for ([_][2]usize{ .{ 0, 1 }, .{ 0, 2 }, .{ 2, 0 } }) |pair| {
        const move = [_]elementary.Instruction{.{
            .operation = .{ .property = .{ .target = ports[pair[1]], .source = ports[pair[0]], .action = .move_linear } },
            .diagnostic = @enumFromInt(18),
        }};
        var cursor: elementary.Instruction.Cursor = .{ .remaining = &move };
        var callee = try S.publishInstructions(a, ports[0..3], &cursor);
        defer callee.deinit(a);
        for ([_]S.FlowEdge{
            .{ .target = 1, .accesses = &move, .lifetimes = frame },
            .{ .target = 1, .effect = &callee, .lifetimes = frame, .call_transition = .{
                .coordinates = &.{ 0, 1, 2 },
                .origins = &.{},
                .input_count = 3,
            } },
        }) |edge| {
            var demand: ?S.Draw.Request = null;
            var path = (try edge.applyPath(a, &incoming, &.{}, false, &demand)).?;
            defer path.effect.deinit(a);
            const private = pair[0] != 2 and pair[1] != 2;
            for ([_]bool{ false, true }) |hidden| {
                const vacant: S.Value = .{ .custody = null };
                var input = [_]S.Value{ vacant, vacant, vacant, .{ .boolean = hidden } };
                input[pair[0]] = .{ .custody = 42 };
                var output: [4]S.Value = undefined;
                const expected: S.Outcome = if (hidden and !private) .{ .failure = retained } else .normal;
                try std.testing.expectEqualDeep(expected, try path.effect.executeChecked(a, &.{ 0, 1, 2, 3 }, &input, &output, 1));
                if (expected == .normal) {
                    try std.testing.expectEqualDeep(vacant, output[pair[0]]);
                    try std.testing.expectEqualDeep(input[pair[0]], output[pair[1]]);
                }
            }
        }
    }
}

test "compositional active path protects the union of a hidden choice without opening it" {
    const a = std.testing.allocator;
    const S = EffectSummary;
    const ports = [_]Property{
        .{ .region = Property.lexicalRegion(0), .kind = .generation },
        .{ .region = Property.lexicalRegion(1), .kind = .generation },
        .{ .region = Property.lexicalRegion(2), .kind = .generation },
        .{ .region = Property.lexicalRegion(3), .kind = .generation },
        .{ .region = 4, .kind = .reference_origin },
        .{ .region = 4, .kind = .generation_snapshot },
        .{ .region = 5, .kind = .reference_origin },
        .{ .region = 5, .kind = .generation_snapshot },
        .{ .region = 4, .kind = .local_control },
    };
    var builder = try S.Builder.init(a, &ports, null);
    defer builder.deinit(a);
    var places: [3]S.Id = undefined;
    var versions: [4]S.Id = undefined;
    for (&versions, 0..) |*version, i| {
        version.* = try builder.intern(a, .{ .input = @intCast(i) });
        try builder.appendOutput(a, version.*);
        if (i < places.len) places[i] = try builder.intern(a, .{ .storage_identity = @intCast(i) });
    }
    try builder.appendOutput(a, places[0]);
    try builder.appendOutput(a, versions[0]);
    // The second arm alone keeps place 2 alive, solely as a bound.
    for ([_][3]S.Id{ places, versions[0..3].* }) |roots| {
        const bounded = try builder.intern(a, .{ .restricted = .{ roots[1], roots[2] } });
        try builder.appendOutput(a, try S.Draw.project(&builder, a, try builder.freshName(), 0, &.{ roots[1], bounded }));
    }
    try builder.appendOutput(a, .yes);
    var entry = try builder.freeze(a);
    defer entry.deinit(a);
    const retained: DiagnosticId = @enumFromInt(17);
    for (ports[0..4], 0..) |place, i| {
        const change: elementary.Instruction = .{ .operation = .{ .property = .{ .target = place, .action = .fresh } } };
        const edge: S.FlowEdge = .{
            .target = 1,
            .accesses = &.{change},
            .lifetimes = .{ .ranges = &.{.{ .first = 4, .active = 8, .open = false }}, .diagnostic = retained },
        };
        var demand: ?S.Draw.Request = null;
        var path = (try edge.applyPath(a, &entry, &.{}, false, &demand)).?;
        defer path.effect.deinit(a);
        try std.testing.expectEqual(i == 3, path.effect.has_normal_exit);
        if (i == 3) {
            try std.testing.expect(path.effect.has_draws);
        } else {
            try std.testing.expectEqual(retained, path.effect.checks.items[0].origin.?);
        }
    }
}

test "compositional population splits preserve every bijection of bundles through a call" {
    const S = EffectSummary;
    const a = std.testing.allocator;
    const I = elementary.Instruction;
    const error_site: DiagnosticId = @enumFromInt(17);
    const kinds = [_]Property.Kind{ .value_occupied, .value_custody, .value_custody, .reference_origin, .generation_snapshot };
    const width = kinds.len;
    const root = 3 * width;
    var ports: [root + 1]Property = undefined;
    var mapping: [root]u32 = undefined;
    var openings: [3]S.Opening = undefined;
    var takes: [3]S.FlowEdge = undefined;
    for (0..3) |i| {
        for (kinds, 0..) |kind, j| {
            const slot = i * width + j;
            mapping[slot] = @intCast(slot);
            ports[slot] = .{ .region = @intCast(slot), .kind = kind };
        }
        openings[i] = .{ .root = root, .destination = .{ .start = @intCast(i * width), .width = width }, .missing = error_site };
        takes[i] = .{ .target = 3 + i, .openings = openings[i..][0..1] };
    }
    ports[root] = .{ .region = root, .kind = .remainder };

    // The caller already owns one member. The two others arrive together.
    const begin = [_]I{
        .{ .operation = .{ .population = .{ .root = root, .action = .begin } } },
        .{ .operation = .{ .population = .{ .root = root, .action = .{ .insert = .{ .start = 0, .width = width } } } }, .diagnostic = error_site },
    };
    var cursor: I.Cursor = .{ .remaining = &.{
        .{ .operation = .{ .population = .{ .root = 2 * width, .action = .{ .insert = .{ .start = 0, .width = width } } } }, .diagnostic = error_site },
        .{ .operation = .{ .population = .{ .root = 2 * width, .action = .{ .insert = .{ .start = width, .width = width } } } }, .diagnostic = error_site },
    } };
    var add = try S.publishInstructions(a, ports[width..], &cursor);
    defer add.deinit(a);
    const call: S.FlowEdge = .{ .target = 2, .effect = &add, .call_transition = .{
        .coordinates = &.{ 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 },
        .input_count = 2 * width + 1,
        .origins = &.{},
    } };
    const start: S.FlowEdge = .{ .target = 1, .accesses = &begin };
    const short = [_][]const S.FlowEdge{ &.{start}, &.{call}, takes[0..1], takes[1..2], &.{} };
    var pending = try S.closeFlow(a, &ports, &short, 0, 4);
    defer pending.deinit(a);
    try std.testing.expectError(error.OutstandingCustody, pending.projectBoundary(a, ports[0..root], root, &.{}));

    const full = [_][]const S.FlowEdge{ &.{start}, &.{call}, takes[0..1], takes[1..2], takes[2..3], &.{} };
    var complete = try S.closeFlow(a, &ports, &full, 0, 5);
    defer complete.deinit(a);
    var published = try complete.projectBoundary(a, ports[0..root], root, &.{});
    defer published.deinit(a);
    try std.testing.expectEqual(1, published.effects.items.len);
    const summary = &published.effects.items[0];
    try std.testing.expect(summary.has_draws);
    try std.testing.expectEqual(.mixed, try summary.exitEntryRelation(a, 1, null, 1));
    try std.testing.expectEqual(.never, try summary.exitEntryRelation(a, 1, null, 2));
    const forward: S.FlowEdge = .{ .target = 1, .effect = summary, .call_transition = .{
        .coordinates = &mapping,
        .input_count = root,
        .origins = &.{},
    } };
    var wrapper = try S.closeFlow(a, ports[0..root], &.{ &.{forward}, &.{} }, 0, 1);
    defer wrapper.deinit(a);
    try std.testing.expectEqual(1, wrapper.effects.items.len);
    const returned = &wrapper.effects.items[0];
    try std.testing.expect(try returned.sameEffect(a, summary));

    // Only the concrete oracle asks for all assignments.
    var concrete: S.Closure = .{};
    defer concrete.deinit(a);
    var inputs = S.Draw.Refinements{ .first = returned.share() };
    defer inputs.deinit(a);
    while (try inputs.next(a)) |cut| {
        var state = cut;
        defer state.deinit(a);
        for (state.outputs.items) |id| {
            const node = state.nodes.items[@intFromEnum(id)];
            if (node != .draw) continue;
            try inputs.demand(a, &state, node.draw.request(null));
            break;
        } else {
            try concrete.effects.ensureUnusedCapacity(a, 1);
            concrete.effects.appendAssumeCapacity(state.share());
        }
    }
    try std.testing.expectEqual(6, concrete.effects.items.len);
    // Enumerate all mappings to two counters, including shared captures.
    // Every concrete result must be a permutation of the original tuples.
    for (0..8) |bits| {
        var input: [root]S.Value = undefined;
        for (0..3) |i| {
            const counter: u32 = @intCast((bits >> @intCast(i)) & 1);
            input[i * width ..][0..width].* = .{
                .{ .boolean = true },             .{ .custody = i + 1 },                                        .{ .custody = i + 10 },
                .{ .reference_origin = counter }, .{ .generation = .{ .invocation = 0, .name = counter + 4 } },
            };
        }
        var permutations = std.StaticBitSet(27).initEmpty();
        for (concrete.effects.items) |*effect| {
            for (effect.nodes.items) |node| try std.testing.expect(node != .product and node != .member);
            var output: [root]S.Value = undefined;
            try std.testing.expectEqualDeep(S.Outcome.normal, try effect.executeChecked(a, &mapping, &input, &output, 1));
            var permutation: usize = 0;
            var seen = std.StaticBitSet(3).initEmpty();
            for (0..3) |i| {
                const tuple = output[i * width ..][0..width];
                const source: usize = @intCast(tuple[1].custody.? - 1);
                try std.testing.expect(source < 3 and !seen.isSet(source));
                try std.testing.expectEqualDeep(input[source * width ..][0..width].*, tuple.*);
                seen.set(source);
                permutation = permutation * 3 + source;
            }
            permutations.set(permutation);
        }
        try std.testing.expectEqual(6, permutations.count());
    }
}

test "compositional exhaustion is an ordered requirement on one linear tail" {
    const S = EffectSummary;
    const I = elementary.Instruction;
    const a = std.testing.allocator;
    const failure: DiagnosticId = @enumFromInt(31);
    const ports = [_]Property{
        .{ .region = 0, .kind = .remainder },
        .{ .region = 1, .kind = .remainder },
        .{ .region = 2, .kind = .value_occupied },
    };
    const close: I = .{ .operation = .{ .population = .{ .root = 0, .action = .require_empty } }, .diagnostic = failure };
    var cursor: I.Cursor = .{ .remaining = &.{close} };
    var seal = try S.publishInstructions(a, ports[0..1], &cursor);
    defer seal.deinit(a);
    try std.testing.expectEqual(1, seal.checks.items.len);
    try std.testing.expectEqual(.exhausted, seal.checks.items[0].use);
    var twice = try seal.then(a, &seal);
    defer twice.deinit(a);
    try std.testing.expect(try seal.sameEffect(a, &twice));

    // The checked path may normalize this tail. It cannot reset a sibling.
    const reset: I = .{ .operation = .{ .population = .{ .root = 1, .action = .begin } } };
    var forged = try S.closeFlow(a, &ports, &.{ &.{.{ .target = 1, .accesses = &.{ close, reset } }}, &.{} }, 0, 1);
    defer forged.deinit(a);
    try std.testing.expectError(error.OutstandingCustody, forged.projectLocals(a, &ports, ports.len));

    // Substitute the same summary on two different roots of the same graph.
    const insert: I = .{ .operation = .{ .population = .{ .root = 0, .action = .{ .insert = .{ .start = 2, .width = 1 } } } }, .diagnostic = @enumFromInt(32) };
    const fill: I = .{ .operation = .{ .property = .{ .target = ports[2], .action = .{ .set = true } } } };
    cursor.remaining = &.{ close, reset, fill, insert };
    var before = try S.publishInstructions(a, &ports, &cursor);
    defer before.deinit(a);
    var unrelated = try before.thenBound(a, &twice, &.{1});
    defer unrelated.deinit(a);
    try std.testing.expect(try before.sameEffect(a, &unrelated));
    var rejected = try unrelated.thenBound(a, &twice, &.{0});
    defer rejected.deinit(a);
    try std.testing.expect(!rejected.has_normal_exit);
    try std.testing.expectEqual(failure, rejected.checks.items[rejected.checks.items.len - 1].origin.?);
}

test "compositional population may only start empty behind a private boundary" {
    const S = EffectSummary;
    const a = std.testing.allocator;
    const ports = [_]Property{.{ .region = 0, .kind = .remainder }};
    const reset: S.FlowEdge = .{ .target = 1, .accesses = &.{
        .{ .operation = .{ .population = .{ .root = 0, .action = .begin } } },
    } };
    var flow = try S.closeFlow(a, &ports, &.{ &.{reset}, &.{} }, 0, 1);
    defer flow.deinit(a);
    var private = try flow.projectLocals(a, &.{}, 0);
    defer private.deinit(a);
    try std.testing.expectError(error.OutstandingCustody, flow.projectLocals(a, &ports, ports.len));
}

test "compositional publication checks a late domain input in its original coordinates" {
    const S = EffectSummary;
    const a = std.testing.allocator;
    const ports = [_]Property{
        .{ .region = 0, .kind = .remainder },
        .{ .region = 1, .kind = .remainder },
    };
    const initialize: elementary.Instruction = .{ .operation = .{ .population = .{ .root = 0, .action = .begin } } };
    const close: elementary.Instruction = .{
        .operation = .{ .population = .{ .root = 1, .action = .require_empty } },
        .diagnostic = @enumFromInt(31),
    };
    var flow = try S.closeFlow(a, &ports, &.{ &.{.{ .target = 1, .accesses = &.{ initialize, close } }}, &.{} }, 0, 1);
    defer flow.deinit(a);
    var public = try flow.projectLocals(a, ports[1..], 1);
    defer public.deinit(a);
    try std.testing.expectEqual(1, public.effects.items.len);
    try std.testing.expect(public.effects.items[0].requiresEmpty(0));
    // Both roots are now empty. Only the second was proved empty on entry.
    try std.testing.expectError(error.OutstandingCustody, flow.projectLocals(a, ports[0..1], 1));
}

test "compositional population refuses net growth without an inductive invariant" {
    const S = EffectSummary;
    const a = std.testing.allocator;
    const ports = [_]Property{
        .{ .region = 0, .kind = .remainder },
        .{ .region = 1, .kind = .value_occupied },
    };
    const begin: S.FlowEdge = .{ .target = 1, .accesses = &.{
        .{ .operation = .{ .population = .{ .root = 0, .action = .begin } } },
    } };
    const grow: S.FlowEdge = .{ .target = 1, .accesses = &.{
        .{ .operation = .{ .property = .{ .target = ports[1], .action = .{ .set = true } } } },
        .{ .operation = .{ .population = .{ .root = 0, .action = .{ .insert = .{ .start = 1, .width = 1 } } } }, .diagnostic = @enumFromInt(28) },
    } };
    try std.testing.expectError(error.UnsupportedPopulationGrowth, S.closeFlow(a, &ports, &.{ &.{begin}, &.{ grow, .{ .target = 2 } }, &.{} }, 0, 2));
}

test "compositional mixed populations preserve every selected bundle and exactly its complement" {
    const S = EffectSummary;
    const I = elementary.Instruction;
    const a = std.testing.allocator;
    const site: DiagnosticId = @enumFromInt(17);
    const fields = [_]Property.Kind{ .value_occupied, .value_custody, .reference_origin, .generation_snapshot };
    const width = fields.len;
    const added = 2;
    const capacity = 6;
    const root = capacity * width;
    const tuple = root + 1;
    var ports: [tuple + width]Property = undefined;
    ports[root] = .{ .region = root, .kind = .remainder };
    for (fields, 0..) |kind, j|
        ports[tuple + j] = .{ .region = @intCast(tuple + j), .kind = if (kind == .reference_origin) .generation else kind };
    var inserts: [capacity]I = undefined;
    for (&inserts, 0..) |*op, i| {
        for (fields, 0..) |kind, j| {
            const port = i * width + j;
            ports[port] = .{ .region = @intCast(port), .kind = kind };
        }
        op.* = .{ .operation = .{ .population = .{
            .root = root,
            .action = .{ .insert = .{ .start = @intCast(i * width), .width = width } },
        } }, .diagnostic = site };
    }

    // Build the open effect once. The callee adds two whole owners
    // and selects into the first vacated carrier.
    var cursor: I.Cursor = .{ .remaining = inserts[0..added] };
    var prefix = try S.publishInstructions(a, &ports, &cursor);
    defer prefix.deinit(a);
    const edge: S.FlowEdge = .{ .target = 0, .openings = &.{.{
        .root = root,
        .destination = .{ .start = 0, .width = width },
        .parameters = &.{.{ .start = tuple, .width = width }},
        .missing = site,
    }} };
    var request: ?S.Draw.Request = null;
    var frontier: S.Frontier = .{};
    var cut = try edge.openPopulations(a, &prefix, &request, &frontier);
    defer cut.deinit(a);
    const use: I = .{ .operation = .{ .property = .{ .target = ports[0], .action = .{ .require = true } } }, .diagnostic = site };
    // Preparing selection is not evidence that it is reached. A
    // preceding failure survives even when the supply disappears.
    const earlier: DiagnosticId = @enumFromInt(19);
    const fail: I = .{ .operation = .{ .property = .{ .target = ports[width], .action = .{ .require = true } } }, .diagnostic = earlier };
    var stopped = try cut.thenInstructions(a, &.{ fail, use });
    defer stopped.deinit(a);
    try std.testing.expect(!stopped.has_normal_exit);
    try std.testing.expectEqual(earlier, stopped.checks.getLast().origin.?);
    for (stopped.checks.items) |check| try std.testing.expect(check.use != .supply);
    for (stopped.nodes.items) |node| try std.testing.expect(node != .member and node != .product);

    var effect = try cut.thenInstructions(a, &.{use});
    defer effect.deinit(a);
    try std.testing.expect(effect.requiresValue(tuple) and !effect.has_draws);
    try std.testing.expectEqual(0, try effect.memberCount());

    var mapping: [ports.len]u32 = undefined;
    for (&mapping, 0..) |*to, i| to.* = @intCast(i);
    // Reverse the inputs at the seam. The observation in the
    // detached caller carrier is a value, not referent storage.
    for (0..width) |j| std.mem.swap(u32, &mapping[j], &mapping[width + j]);
    var actual = ports;
    actual[tuple + 2].kind = .reference_origin;
    var call: S.FlowEdge = .{ .target = 0, .effect = &effect, .call_transition = .{
        .input_count = ports.len,
        .coordinates = &mapping,
        .origins = &.{},
    } };
    var slots = [_]S.Opening{.{ .root = root, .destination = .{ .start = tuple, .width = width }, .requirement = tuple, .missing = site }};
    try call.bindOpenings(&slots);
    try std.testing.expect(slots[0].supply != null);
    cursor.remaining = &.{
        .{ .operation = .{ .population = .{ .root = root, .action = .begin } } },
        .{ .operation = .{ .property = .{ .target = actual[tuple], .action = .{ .set = false } } } },
        .{ .operation = .{ .property = .{ .target = actual[tuple + 1], .action = .clear_custody } } },
    };
    var vacant = try S.publishInstructions(a, &actual, &cursor);
    defer vacant.deinit(a);
    for (added..capacity + 1) |count| {
        var entry = try vacant.thenInstructions(a, inserts[added..count]);
        defer entry.deinit(a);
        frontier = .{};
        var opened = try call.openPopulations(a, &entry, &request, &frontier);
        defer opened.deinit(a);
        try std.testing.expect(request == null and opened.has_draws);
        const draw = opened.nodes.items[@intFromEnum(opened.outputs.items[tuple + 1])].draw;
        var choices = std.StaticBitSet(capacity).initEmpty();
        for (0..count) |candidate| {
            var fixed = try draw.bind(a, &opened, candidate);
            defer fixed.deinit(a);
            const nodes = fixed.nodes.items;
            const selected = nodes[@intFromEnum(fixed.outputs.items[tuple + 1])].input / width;
            try std.testing.expect(selected < count and !choices.isSet(selected));
            choices.set(selected);
            for (1..width) |j|
                try std.testing.expectEqual(selected * width + j, nodes[@intFromEnum(fixed.outputs.items[tuple + j])].input);

            var seen = std.StaticBitSet(capacity).initEmpty();
            seen.set(selected);
            var rest = fixed.outputs.items[root];
            while (rest != .no) {
                const pair = nodes[@intFromEnum(rest)].member;
                var field = nodes[@intFromEnum(pair[0])].product.parts[1];
                const index = nodes[@intFromEnum(nodes[@intFromEnum(field)].product.parts[0])].input / width;
                try std.testing.expect(index < count and !seen.isSet(index));
                seen.set(index);
                for (1..width) |j| {
                    const part = nodes[@intFromEnum(field)].product;
                    try std.testing.expectEqual(fields[j], part.kind);
                    try std.testing.expectEqual(index * width + j, nodes[@intFromEnum(part.parts[0])].input);
                    field = part.parts[1];
                }
                try std.testing.expect(field == .no);
                rest = pair[1];
            }
            try std.testing.expectEqual(count, seen.count());
        }
        try std.testing.expectEqual(count, choices.count());
    }
}

test "compositional population quotients only the order of hidden occurrences" {
    const S = EffectSummary;
    const a = std.testing.allocator;
    const I = elementary.Instruction;
    const kinds = [_]Property.Kind{ .value_occupied, .value_custody, .reference_origin, .generation_snapshot };
    const count = 6;
    const root = count * kinds.len;
    const site: DiagnosticId = @enumFromInt(17);
    var ports: [root + 1]Property = undefined;
    var steps: [count + 1]I = undefined;
    ports[root] = .{ .region = root, .kind = .remainder };
    steps[0] = .{ .operation = .{ .population = .{ .root = root, .action = .begin } } };
    for (steps[1..], 0..) |*step, i| {
        const base = i * kinds.len;
        for (kinds, 0..) |kind, j| ports[base + j] = .{ .region = @intCast(base + j), .kind = kind };
        step.* = .{
            .operation = .{ .population = .{ .root = root, .action = .{ .insert = .{ .start = @intCast(base), .width = kinds.len } } } },
            .diagnostic = site,
        };
    }
    var cursor: I.Cursor = .{ .remaining = &steps };
    var seeded = try S.publishInstructions(a, &ports, &cursor);
    defer seeded.deinit(a);
    const opening: S.Opening = .{ .root = root, .destination = .{ .start = 0, .width = kinds.len }, .missing = site };
    const refresh: S.FlowEdge = .{ .target = 0, .openings = &.{opening}, .accesses = steps[1..2] };
    const take: S.FlowEdge = .{ .target = 0, .openings = &.{opening} };
    var selected: S.Closure = .{};
    defer selected.deinit(a);
    var index: S.EffectIndex = .empty;
    defer index.deinit(a);
    // Moving any one occurrence to the front generates all permutations.
    // Every generator must be covered by the entry state itself, but
    // observing the selected token must keep all six possibilities.
    var request: ?S.Draw.Request = null;
    var frontier: S.Frontier = .{};
    var symbolic = try take.openPopulations(a, &seeded, &request, &frontier);
    defer symbolic.deinit(a);
    const draw = symbolic.nodes.items[@intFromEnum(symbolic.outputs.items[1])].draw;
    // A round trip is an identity before any particular member is
    // chosen. Nothing from the private permutation should survive.
    var restored = (try refresh.applyPath(a, &symbolic, &.{}, false, &request)).?;
    defer restored.effect.deinit(a);
    try std.testing.expect(request == null and !restored.effect.has_draws);
    try std.testing.expect(try seeded.sameEffect(a, &restored.effect));

    // Force the second occurrence first. The remaining five choices
    // for the first must all exclude exactly the same complete row.
    const other: S.Opening = .{ .root = root, .destination = .{ .start = kinds.len, .width = kinds.len }, .missing = site };
    const again: S.FlowEdge = .{ .target = 0, .openings = &.{other} };
    frontier = .{};
    var pair = try again.openPopulations(a, &symbolic, &request, &frontier);
    defer pair.deinit(a);
    // The same two cuts at one call must produce exactly the serial
    // permutation and complement, even with reversed formal parameters.
    const formals = [_]Property{ ports[kinds.len], ports[0] };
    var demands: I.Cursor = .{ .remaining = &.{
        .{ .operation = .{ .property = .{ .target = formals[1], .action = .{ .require = true } } }, .diagnostic = site },
        .{ .operation = .{ .property = .{ .target = formals[0], .action = .{ .require = true } } }, .diagnostic = site },
    } };
    var callee = try S.publishInstructions(a, &formals, &demands);
    defer callee.deinit(a);
    var call: S.FlowEdge = .{ .target = 0, .effect = &callee, .call_transition = .{
        .input_count = 2,
        .coordinates = &.{ kinds.len, 0 },
        .origins = &.{},
    } };
    var slots = [_]S.Opening{ other, opening };
    slots[0].requirement = 0;
    slots[1].requirement = 1;
    try call.bindOpenings(&slots);
    frontier = .{};
    var joint = try call.openPopulations(a, &seeded, &request, &frontier);
    defer joint.deinit(a);
    try std.testing.expect(request == null and try pair.sameEffect(a, &joint));
    for (0..2) |rank| {
        for (0..kinds.len) |j| {
            const projection = pair.nodes.items[@intFromEnum(pair.outputs.items[rank * kinds.len + j])].draw;
            try std.testing.expectEqual(draw.name, projection.name);
            try std.testing.expectEqual(rank, projection.rank);
            const first = pair.nodes.items[@intFromEnum(pair.outputs.items[j])].draw;
            try std.testing.expectEqual(first.column, projection.column);
        }
    }
    const second = pair.nodes.items[@intFromEnum(pair.outputs.items[kinds.len + 1])].draw;
    var late = try second.bind(a, &pair, 2);
    defer late.deinit(a);
    const earlier = late.nodes.items[@intFromEnum(late.outputs.items[1])].draw;
    var seen = std.StaticBitSet(count).initEmpty();
    for (0..count - 1) |i| {
        var fixed = try earlier.bind(a, &late, i);
        defer fixed.deinit(a);
        try std.testing.expect(!fixed.has_draws);
        const first = fixed.nodes.items[@intFromEnum(fixed.outputs.items[0])].input / kinds.len;
        const last = count - 1 - 2;
        try std.testing.expect(first != last and !seen.isSet(first));
        seen.set(first);
        for (0..kinds.len) |j| {
            try std.testing.expectEqual(first * kinds.len + j, fixed.nodes.items[@intFromEnum(fixed.outputs.items[j])].input);
            try std.testing.expectEqual(last * kinds.len + j, fixed.nodes.items[@intFromEnum(fixed.outputs.items[kinds.len + j])].input);
        }
        try std.testing.expectEqual(count - 2, try fixed.memberCount());
    }
    for (0..count) |ordinal| {
        var bound = try draw.bind(a, &symbolic, ordinal);
        defer bound.deinit(a);
        var demand: ?S.Draw.Request = null;
        var path = (try refresh.applyPath(a, &bound, &.{}, false, &demand)).?;
        defer path.effect.deinit(a);
        try std.testing.expectEqual(try seeded.rootHash(), try path.effect.rootHash());
        try std.testing.expect(try seeded.sameEffect(a, &path.effect));
        try selected.appendDistinct(a, &index, bound.share());
    }
    try std.testing.expectEqual(count, selected.effects.items.len);
}

test "compositional population discharges only universal checks on correlated observations" {
    const S = EffectSummary;
    const a = std.testing.allocator;
    var b = try S.Builder.init(a, &.{}, null);
    defer b.deinit(a);
    var demand: ?S.Draw.Request = null;
    b.demand = &demand;
    const site: DiagnosticId = @enumFromInt(17);
    const x = try b.intern(a, .{ .fresh = try b.freshName() });
    const y = try b.intern(a, .{ .fresh = try b.freshName() });
    const z = try b.intern(a, .{ .fresh = try b.freshName() });
    const snapshot = try S.Draw.project(&b, a, try b.freshName(), 0, &.{ x, y, x });
    const draw = b.effect.nodes.items[@intFromEnum(snapshot)].draw;
    const distinct = try S.Draw.project(&b, a, draw.name, draw.rank, &.{ y, x, z });
    const stale = try S.Draw.project(&b, a, draw.name, draw.rank, &.{ x, z, x });
    try std.testing.expect(try b.recordCheck(a, .{ .operand = snapshot, .expected = false, .other = distinct, .origin = site }));
    try std.testing.expect(demand == null and b.effect.checks.items.len == 0);

    // One stale candidate prevents treating the whole column as current.
    // Conversely fresh versus a selection containing it is not disjoint.
    try std.testing.expectError(error.ResolveDraw, b.recordCheck(a, .{ .operand = snapshot, .expected = true, .other = stale, .origin = site }));
    try std.testing.expectEqual(draw.name, demand.?.name);
    demand = null;
    try std.testing.expectError(error.ResolveDraw, b.recordAtomicCheck(a, .{ .operand = x, .expected = false, .other = snapshot, .origin = site }));
    try std.testing.expectEqual(draw.name, demand.?.name);
    demand = null;
    const independent = try S.Draw.project(&b, a, draw.name, 1, &.{ y, x, z });
    try std.testing.expectError(error.ResolveDraw, b.recordCheck(a, .{ .operand = snapshot, .expected = false, .other = independent, .origin = site }));
    try std.testing.expectEqual(draw.rank, demand.?.rank);
}

test "compositional population renames hidden and visible identities together" {
    const S = EffectSummary;
    const a = std.testing.allocator;
    const ports = [_]Property{
        .{ .region = 0, .kind = .remainder },
        .{ .region = 1, .kind = .generation_snapshot },
    };
    const build = struct {
        fn effect(order: []const u32, observed: u32) !S {
            var b = try S.Builder.init(a, &ports, null);
            defer b.deinit(a);
            var tail = try b.intern(a, .{ .input = 0 });
            for (order) |name| {
                const generation = try b.intern(a, .{ .fresh = name });
                const bundle = try b.intern(a, .{ .product = .{ .kind = .generation_snapshot, .parts = .{ generation, .no } } });
                tail = try b.intern(a, .{ .member = .{ bundle, tail } });
            }
            try b.appendOutput(a, tail);
            try b.appendOutput(a, try b.intern(a, .{ .fresh = observed }));
            return b.freeze(a);
        }
    }.effect;
    var pair = try build(&.{ 1, 2 }, 1);
    defer pair.deinit(a);
    var renamed = try build(&.{ 4, 3 }, 4);
    defer renamed.deinit(a);
    try std.testing.expect(try pair.sameEffect(a, &renamed));
    // Fresh names have identical fingerprints. Multiplicity and their
    // relation to the external observation must still be checked exactly.
    var repeated = try build(&.{ 1, 1 }, 1);
    defer repeated.deinit(a);
    var unrelated = try build(&.{ 1, 2 }, 3);
    defer unrelated.deinit(a);
    var shorter = try build(&.{1}, 1);
    defer shorter.deinit(a);
    for ([_]*S{ &repeated, &unrelated }) |other| {
        try std.testing.expectEqual(try pair.rootHash(), try other.rootHash());
        try std.testing.expect(!try pair.sameEffect(a, other));
    }
    try std.testing.expect(!try pair.sameEffect(a, &shorter));
}

test "compositional population may reopen only an unobserved, unchanged cut" {
    const S = EffectSummary;
    const a = std.testing.allocator;
    const ports = [_]Property{
        .{ .region = 0, .kind = .remainder },
        .{ .region = 1, .kind = .value_occupied },
        .{ .region = 1, .kind = .value_custody },
        .{ .region = 2, .kind = .generation },
        .{ .region = 2, .kind = .generation_snapshot },
        .{ .region = 2, .kind = .backing_valid },
        .{ .region = 3, .kind = .reference_origin },
    };
    const opening: S.Opening = .{ .root = 0, .destination = .{ .start = 1, .width = 5 }, .missing = @enumFromInt(21) };
    const Case = enum { intact, escaped, guarded, substituted, renewed, other_token, other_tail };
    for (std.enums.values(Case)) |case| {
        var b = try S.Builder.init(a, &ports, null);
        defer b.deinit(a);
        var entry: [ports.len]S.Id = undefined;
        for (&entry, 0..) |*id, i| id.* = try b.intern(a, .{ .input = @intCast(i) });
        const origin = try b.intern(a, .{ .storage_identity = 3 });
        const vacant = try b.intern(a, .vacant_custody);
        try std.testing.expect(try b.recordCheck(a, .{ .operand = entry[1], .expected = true, .origin = opening.missing }));
        try std.testing.expect(try b.recordCheck(a, .{ .operand = entry[2], .expected = false, .other = vacant, .origin = opening.missing }));
        if (case == .guarded) try b.appendCheck(a, .{ .operand = entry[5], .expected = true, .origin = null });
        const fields = [_]S.Id{
            .yes,
            if (case == .other_token) try b.intern(a, .{ .fresh_custody = 0 }) else entry[2],
            if (case == .substituted) entry[6] else origin,
            if (case == .renewed) try b.intern(a, .{ .fresh = 1 }) else entry[4],
            entry[5],
        };
        var bundle: S.Id = .no;
        var i: usize = fields.len;
        while (i != 0) {
            i -= 1;
            const kind = if (i == 2) Property.Kind.reference_origin else ports[1 + i].kind;
            bundle = try b.intern(a, .{ .product = .{ .kind = kind, .parts = .{ fields[i], bundle } } });
        }
        const domain = try b.intern(a, .{ .member = .{ bundle, if (case == .other_tail) .no else entry[0] } });
        try b.effect.outputs.appendSlice(a, &.{ domain, .no, vacant, entry[3], entry[4], entry[5], if (case == .escaped) origin else entry[6] });
        const checks = b.effect.checks.items.len;
        try opening.refocus(a, &b, opening.destination);
        try std.testing.expectEqual(checks, b.effect.checks.items.len);
        if (case == .intact) {
            try std.testing.expectEqualSlices(S.Id, &entry, b.effect.outputs.items);
        } else {
            try std.testing.expectEqual(domain, b.effect.outputs.items[0]);
            try std.testing.expectEqual(S.Id.no, b.effect.outputs.items[1]);
            try std.testing.expectEqual(vacant, b.effect.outputs.items[2]);
        }
    }
}
