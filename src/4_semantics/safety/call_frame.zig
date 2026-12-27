//! Linear obligations of one ordinary call. Argument layouts are fixed
//! when lowering the call. Only composition knows the selected storage
//! and which normal exits remain reachable.
const std = @import("std");
const Graph = @import("../global/graph.zig");
const value_shape = @import("value_shape.zig");
const Property = @import("effect_instruction.zig").Property;
const EffectSummary = @import("effect_summary.zig").EffectSummary;
const Port = @import("value_ports.zig").ValuePort(Graph.GlobalBindingId);
const OperandPort = @import("value_ports.zig").ValuePort(Graph.GlobalNodeId);

pub const CallFrame = struct {
    graph: *const Graph.GlobalSemanticGraph,
    layout: []const Port,
    owners: EntryOwners = .empty,

    const EntryOwners = std.AutoArrayHashMapUnmanaged(Property, EntryOwner);

    const EntryOwner = struct {
        source: union(enum) { place: Port.View, value: OperandPort.View },
        writable: bool = false,
    };

    // Claims belong to a single application, never to the shared edge.
    const Claims = struct {
        uses: ?*const Use = null,
        outgoing: bool = false,
        needs_disposition: bool = false,
        renewed: bool = true,
        const Use = struct {
            when: []const EffectSummary.BoundView.Decisions.Choice,
            next: ?*const Use,
        };

        fn account(owners: *const EntryOwners, claims: []Claims, allocator: std.mem.Allocator, arena: std.mem.Allocator, view: EffectSummary.BoundView, use: EffectSummary.BoundView.Disposition) !void {
            while (true) {
                if (try view.custodyOrigin(allocator, use)) |token| {
                    if (owners.getIndex(token)) |i| {
                        const source = &claims[i];
                        source.outgoing = true;
                        try source.claim(arena, view.decisions);
                    }
                }
                if (!view.decisions.advance()) break;
            }
        }

        fn claim(place: *Claims, arena: std.mem.Allocator, decisions: *const EffectSummary.BoundView.Decisions) !void {
            var cursor = place.uses;
            while (cursor) |prior| : (cursor = prior.next) {
                if (!decisions.excludes(prior.when)) return error.UnsupportedBody;
            }
            const use = try arena.create(Use);
            use.* = .{ .when = try arena.dupe(EffectSummary.BoundView.Decisions.Choice, decisions.path.items), .next = place.uses };
            place.uses = use;
        }

        // Disjoint guards of depth d each cover exactly 2^-d of the
        // assignments. Carry pairs towards bit zero to check totality
        // exactly, including guards deeper than the machine word.
        fn covered(place: Claims, allocator: std.mem.Allocator, bits: *std.ArrayList(bool)) !bool {
            bits.clearRetainingCapacity();
            var cursor = place.uses;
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

    pub fn checkReturn(self: *const CallFrame, allocator: std.mem.Allocator, effect: *const EffectSummary, caller: *const EffectSummary, normal: *const EffectSummary, binding: []const u32, origins: []const ?@import("value_ports.zig").Selection) !void {
        var decisions: EffectSummary.BoundView.Decisions = .{ .normal = normal };
        defer decisions.deinit(allocator);
        var view: EffectSummary.BoundView = .{ .effect = effect, .ports = caller.ports, .binding = binding, .origins = origins, .decisions = &decisions, .caller = caller };
        var paths = std.heap.ArenaAllocator.init(allocator);
        defer paths.deinit();
        const arena = paths.allocator();
        var support: std.ArrayList(EffectSummary.BoundView.SelectionSupport) = .empty;
        defer support.deinit(allocator);
        try view.collectOwners(allocator, &support);
        view.support = support.items;
        var extended: EntryOwners = .empty;
        const owners = if (support.items.len == 0) &self.owners else blk: {
            extended = try self.owners.clone(arena);
            for (support.items) |link| {
                if (!Property.isLexicalRegion(link.actual_region)) return error.UnsupportedProjection;
                // Backing storage can also have a lexical coordinate.
                // Only a value with a typed root is a lexical owner.
                const root = Port.placeRoot(self.layout, link.actual_region) orelse {
                    if (link.root != null) return error.UnsupportedProjection;
                    continue;
                };
                const place = Port.view(self.layout, root.binding, &.{});
                const token = Property{ .region = link.actual_region, .kind = .custody };
                if (!std.meta.eql(try place.custody(), token)) return error.UnsupportedProjection;
                if (!effect.requiresWrite(link.formal_region)) return error.UnsupportedBody;
                const entry = try extended.getOrPut(arena, token);
                if (!entry.found_existing) entry.value_ptr.* = .{ .source = .{ .place = place } };
                entry.value_ptr.writable = true;
            }
            break :blk &extended;
        };
        try self.verifyBorrowedRecordEffects(view, owners);
        if (owners.count() == 0) return;
        const claims = try paths.allocator().alloc(Claims, owners.count());
        @memset(claims, .{});
        var bits: std.ArrayList(bool) = .empty;
        defer bits.deinit(allocator);
        // The continuation can observe a token either in a returned
        // value or at a destructor. Check both against the same
        // partition as storage retained or transferred by reference.
        for (effect.checks.items, 0..) |check, index| {
            if (check.use == .destroy) try Claims.account(owners, claims, allocator, paths.allocator(), view, .{ .destruction = index });
        }
        for (effect.ports[binding.len..], binding.len..) |result, port| {
            if (result.kind == .value_custody)
                try Claims.account(owners, claims, allocator, paths.allocator(), view, .{ .result = port });
        }
        // Project each destination independently. Retaining a token
        // and forwarding it are competing uses of that same token.
        for (owners.keys(), owners.values(), claims) |token, owner_layout, *place| {
            if (owner_layout.source == .value) continue;
            const destination = owner_layout.source.place;
            while (true) {
                const change = try EffectSummary.OwnerExit.resolve(view, allocator, token.region);
                if (change != .preserved) {
                    if (!owner_layout.writable) return error.UnsupportedBody;
                    for (destination.layout) |leaf| {
                        if (leaf.binding != destination.key or leaf.property.kind == .occupancy or leaf.property.kind == .custody) continue;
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
                            const owner = owners.getPtr(change.received.source) orelse return error.UnsupportedProjection;
                            const member = switch (owner.source) {
                                inline else => |from| (from.get(leaf.projections, kind) orelse return error.UnsupportedProjection).property,
                            };
                            break :blk .{ .entry = member };
                        } else if (observation) .absent_observation else .vacant_custody;
                        const actual = try view.post(allocator, leaf.property) orelse return error.UnsupportedProjection;
                        if (!std.meta.eql(actual, expected)) return error.UnsupportedProjection;
                        if (observation) continue;
                        const version = try view.post(allocator, .{ .region = leaf.property.region, .kind = .value_generation }) orelse return error.UnsupportedProjection;
                        if (version != .fresh) place.renewed = false;
                    }
                    if (change == .received) {
                        const source = &claims[owners.getIndex(change.received.source) orelse return error.UnsupportedBody];
                        source.outgoing = true;
                        try source.claim(paths.allocator(), &decisions);
                    }
                }
                switch (change) {
                    .preserved => try place.claim(paths.allocator(), &decisions),
                    .vacant => {},
                    .received => |receipt| if (!receipt.renewed) {
                        place.renewed = false;
                    },
                }
                if (change != .preserved and !try view.requiresVacantCustody(token.region)) place.needs_disposition = true;
                if (!decisions.advance()) break;
            }
        }
        // Entry obligations are emitted by the operations that
        // use each place and retain their original control guards.
        for (owners.keys(), owners.values(), claims) |token, owner_layout, place| {
            if (owner_layout.source == .value) while (true) {
                const state = try view.post(allocator, token) orelse return error.UnsupportedProjection;
                if (state != .vacant_custody) return error.UnsupportedProjection;
                if (!decisions.advance()) break;
            };
            if (place.outgoing) {
                if (!place.renewed or !try place.covered(allocator, &bits)) return error.UnsupportedBody;
            } else if (place.needs_disposition) return error.UnsupportedBody;
        }
    }

    fn verifyBorrowedRecordEffects(self: *const CallFrame, view: EffectSummary.BoundView, owners: *const EntryOwners) !void {
        const graph = self.graph;
        const effect = view.effect;
        for (view.binding, 0..) |coordinate, formal| {
            if (coordinate >= view.ports.len) continue;
            // Moving a value binds its own custody and occupancy to the
            // place. Only a borrow has a frame obligation here.
            switch (effect.ports[formal].kind) {
                .value_custody, .value_occupied => continue,
                else => {},
            }
            const actual = view.ports[coordinate];
            if (!Property.isLexicalRegion(actual.region)) continue;
            switch (actual.kind) {
                .occupancy, .generation, .custody, .backing_valid => {},
                else => continue,
            }
            const local: Graph.GlobalBindingId = @enumFromInt(Property.lexicalOrdinal(actual.region));
            if (@intFromEnum(local) >= graph.bindings.items.len) continue;
            if (try view.preservesEntry(formal)) continue;
            const ty = graph.binding(local).ty;
            const transport = value_shape.transport(graph, ty);
            if (transport.movesOwner()) {
                if (!owners.contains(.{ .region = actual.region, .kind = .custody })) return error.UnsupportedBody;
                continue;
            }
            if (!transport.copiesObservations()) continue;
            // The field ports have their own values. Until replacement
            // transports all of them, a call must preserve whole storage.
            if ((actual.kind == .occupancy or actual.kind == .backing_valid) and effect.exitIsBooleanConstant(formal, true))
                continue;
            return error.UnsupportedBody;
        }
    }
};

test "compositional custody claims cover each assignment exactly once" {
    const Place = CallFrame.Claims;
    const allocator = std.testing.allocator;
    var bits: std.ArrayList(bool) = .empty;
    defer bits.deinit(allocator);
    // Each of two controls may be absent, false or true. Compare every
    // subset of the nine guards against four independent concrete runs.
    for (0..512) |subset| {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        var place: Place = .{};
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
