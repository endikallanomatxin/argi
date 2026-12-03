//! Lower inferred relocation contracts into reduced safety summaries.
const std = @import("std");
const relocation = @import("effect_graph.zig");
const effect_block = @import("effect_block.zig");
const Property = effect_block.Property;
const DiagnosticId = effect_block.DiagnosticId;
const EffectSummary = @import("effect_summary.zig").EffectSummary;

// Exercise reduced publication on the relocation summaries inferred
// from the semantic graph, using the same elementary move operations.
pub const ReducedRelocations = struct {
    const Site = @import("../global/graph.zig").GlobalNodeId;
    pub const DiagnosticSite = struct {
        move: ?Site,
        call: ?Site,
        step: u32,

        pub const separation_step = @import("relocation_semantics.zig").separation_step;
    };

    const CacheKey = struct {
        summary: *const relocation.RelocationSummary,
        mapping: []const relocation.Region,
        call: ?Site,
    };
    const CacheContext = struct {
        pub fn hash(_: CacheContext, key: CacheKey) u64 {
            var state = std.hash.Wyhash.init(@intFromPtr(key.summary));
            std.hash.autoHash(&state, key.call);
            state.update(std.mem.sliceAsBytes(key.mapping));
            return state.final();
        }

        pub fn eql(_: CacheContext, left: CacheKey, right: CacheKey) bool {
            return left.summary == right.summary and left.call == right.call and
                std.mem.eql(relocation.Region, left.mapping, right.mapping);
        }
    };
    const Cache = std.HashMapUnmanaged(CacheKey, EffectSummary, CacheContext, std.hash_map.default_max_load_percentage);

    effect: EffectSummary,
    diagnostic_sites: []DiagnosticSite,

    pub fn init(allocator: std.mem.Allocator, summary: *const relocation.RelocationSummary) !ReducedRelocations {
        const ports = try allocator.alloc(Property, try std.math.mul(usize, summary.formals.len, 3));
        defer allocator.free(ports);
        const mapping = try allocator.alloc(relocation.Region, summary.formals.len);
        defer allocator.free(mapping);
        for (mapping, 0..) |*entry, region| {
            const id = std.math.cast(u32, region) orelse return error.InvalidInterface;
            entry.* = @enumFromInt(id);
            ports[region * 3 ..][0..3].* = .{
                .{ .region = id, .kind = .occupancy },
                .{ .region = id, .kind = .authority },
                .{ .region = id, .kind = .observation },
            };
        }
        var sites: std.ArrayList(DiagnosticSite) = .empty;
        defer sites.deinit(allocator);
        var effect = compiled: {
            var cache: Cache = .empty;
            defer {
                var entries = cache.iterator();
                while (entries.next()) |entry| {
                    allocator.free(entry.key_ptr.mapping);
                    entry.value_ptr.deinit(allocator);
                }
                cache.deinit(allocator);
            }
            break :compiled try compile(allocator, summary, ports, mapping, &sites, null, &cache);
        };
        errdefer effect.deinit(allocator);
        std.debug.assert(effect.hasExclusiveRoots());
        const live_sites = try allocator.alloc(DiagnosticSite, effect.checks.items.len);
        for (effect.checks.items, live_sites, 0..) |*check, *site, index| {
            site.* = sites.items[@intFromEnum(check.origin.?)];
            check.origin = @enumFromInt(index);
        }
        return .{ .effect = effect, .diagnostic_sites = live_sites };
    }

    fn inheritedCallSite(summary: *const relocation.RelocationSummary, site: ?Site) ?Site {
        if (site == null) return null;
        for (summary.operations.items) |operation| {
            switch (operation) {
                .move => return site,
                .call => |call| if (call.site == null) return site,
            }
        }
        // Every child installs its own nearest call site.
        return null;
    }

    const MoveStream = struct {
        summary: *const relocation.RelocationSummary,
        mapping: []const relocation.Region,
        sites: *std.ArrayList(DiagnosticSite),
        call_site: ?Site,
        index: usize,
        move_site: ?Site = null,
        instructions: ?relocation.RelocationInstructions = null,
        offset: usize = 0,

        pub fn next(self: *MoveStream, allocator: std.mem.Allocator) !?effect_block.Instruction {
            if (self.instructions == null or self.offset == self.instructions.?.len) {
                if (self.index == self.summary.operations.items.len) return null;
                const operation = self.summary.operations.items[self.index];
                if (operation != .move) return null;
                const move = operation.move;
                self.index += 1;
                self.move_site = move.site;
                self.instructions = relocation.relocationInstructions(.{
                    self.mapping[@intFromEnum(move.regions[0])],
                    self.mapping[@intFromEnum(move.regions[1])],
                }, true);
                self.offset = 0;
            }
            var instruction = self.instructions.?.storage[self.offset];
            self.offset += 1;
            if (instruction.diagnostic) |diagnostic| {
                instruction.diagnostic = try self.recordSite(allocator, @intFromEnum(diagnostic));
            }
            return instruction;
        }
        fn recordSite(self: *MoveStream, allocator: std.mem.Allocator, step: u32) !DiagnosticId {
            const origin = std.math.cast(u32, self.sites.items.len) orelse return error.GraphTooLarge;
            try self.sites.append(allocator, .{ .move = self.move_site, .call = self.call_site, .step = step });
            return @enumFromInt(origin);
        }
    };

    fn compile(allocator: std.mem.Allocator, summary: *const relocation.RelocationSummary, ports: []const Property, mapping: []const relocation.Region, sites: *std.ArrayList(DiagnosticSite), call_site: ?Site, cache: *Cache) anyerror!EffectSummary {
        var result: ?EffectSummary = null;
        errdefer if (result) |*effect| effect.deinit(allocator);
        var index: usize = 0;
        while (index < summary.operations.items.len) {
            if (result) |effect| {
                if (effect.outputs.items.len != ports.len) break;
            }
            var next = switch (summary.operations.items[index]) {
                .move => move: {
                    var stream: MoveStream = .{
                        .summary = summary,
                        .mapping = mapping,
                        .sites = sites,
                        .call_site = call_site,
                        .index = index,
                    };
                    const effect = try EffectSummary.publishInstructions(allocator, ports, &stream);
                    index = stream.index;
                    break :move effect;
                },
                .call => |call| call: {
                    index += 1;
                    var small: [8]relocation.Region = undefined;
                    const nested = if (call.mapping.len <= small.len)
                        small[0..call.mapping.len]
                    else
                        try allocator.alloc(relocation.Region, call.mapping.len);
                    defer if (call.mapping.len > small.len) allocator.free(nested);
                    for (nested, call.mapping) |*region, local| region.* = mapping[@intFromEnum(local)];
                    var key: CacheKey = .{
                        .summary = call.summary,
                        .mapping = nested,
                        .call = inheritedCallSite(call.summary, call.site orelse call_site),
                    };
                    if (cache.getPtr(key)) |cached| break :call cached.share();
                    var compiled = try compile(allocator, call.summary, ports, nested, sites, key.call, cache);
                    errdefer compiled.deinit(allocator);
                    key.mapping = try allocator.dupe(relocation.Region, nested);
                    errdefer allocator.free(key.mapping);
                    try cache.put(allocator, key, compiled);
                    break :call compiled.share();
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
        return result orelse try EffectSummary.publish(allocator, &.{}, ports);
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
        const formals = width / 3;
        if ((if (regions) |bindings| bindings.len else occupancy.len) != formals or
            occupancy.len != writable.len or occupancy.len != observations.len) return error.InvalidInterface;
        const mapping = try allocator.alloc(u32, width);
        defer allocator.free(mapping);
        const input = try allocator.alloc(bool, width);
        defer allocator.free(input);
        const output = try allocator.alloc(bool, width);
        defer allocator.free(output);
        for (0..formals) |formal| {
            const region = if (regions) |bindings| @intFromEnum(bindings[formal]) else @as(u32, @intCast(formal));
            if (region >= occupancy.len) return error.InvalidInterface;
            @memset(mapping[formal * 3 ..][0..3], region);
            input[formal * 3 ..][0..3].* = .{ occupancy[region], writable[region], observations[region] };
        }
        if (self.effect.apply(mapping, input, output)) |diagnostic| return diagnostic;
        for (0..formals) |formal| {
            const region = mapping[formal * 3];
            occupancy[region] = output[formal * 3];
            observations[region] = output[formal * 3 + 2];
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
    try std.testing.expect(retained[0] <= retained[1]);
    try std.testing.expectEqual(retained[1], retained[2]);
    try std.testing.expectEqual(retained[1], retained[3]);
}
