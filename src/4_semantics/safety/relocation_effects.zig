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
        operation: ?Site,
        call: ?Site,
        step: u32,

        pub const separation_step = @import("relocation_semantics.zig").separation_step;
    };

    const Cache = std.AutoHashMapUnmanaged(*const relocation.RelocationSummary, EffectSummary);

    /// One publication session per immutable Semantic Graph.
    pub const Publisher = struct {
        lowering: relocation.RelocationSummaries,
        sites: std.ArrayList(DiagnosticSite) = .empty,
        cache: Cache = .empty,

        pub fn init(allocator: std.mem.Allocator, graph: *const @import("../global/graph.zig").GlobalSemanticGraph) Publisher {
            return .{ .lowering = .{ .allocator = allocator, .graph = graph } };
        }

        pub fn deinit(self: *Publisher) void {
            deinitCache(self.lowering.allocator, &self.cache);
            self.sites.deinit(self.lowering.allocator);
            self.lowering.deinit();
        }

        pub fn infer(self: *Publisher, function: @import("../global/graph.zig").GlobalFunctionId) !EffectSummary {
            const summary = try self.lowering.infer(function);
            return (try publishCached(self.lowering.allocator, summary, &self.sites, &self.cache, &self.lowering)).share();
        }

        pub fn diagnosticSite(self: *const Publisher, origin: DiagnosticId) DiagnosticSite {
            return self.sites.items[@intFromEnum(origin)];
        }
    };

    effect: EffectSummary,
    diagnostic_sites: []DiagnosticSite,

    pub fn init(allocator: std.mem.Allocator, summary: *const relocation.RelocationSummary) !ReducedRelocations {
        var sites: std.ArrayList(DiagnosticSite) = .empty;
        defer sites.deinit(allocator);
        var effect = compiled: {
            var cache: Cache = .empty;
            defer deinitCache(allocator, &cache);
            break :compiled try compile(allocator, summary, &sites, &cache, null);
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

    const MoveStream = struct {
        summary: *const relocation.RelocationSummary,
        sites: *std.ArrayList(DiagnosticSite),
        index: usize,
        operation_site: ?Site = null,
        instructions: ?relocation.RelocationInstructions = null,
        offset: usize = 0,

        pub fn next(self: *MoveStream, allocator: std.mem.Allocator) !?effect_block.Instruction {
            if (self.instructions == null or self.offset == self.instructions.?.len) {
                if (self.index == self.summary.operations.items.len) return null;
                const operation = self.summary.operations.items[self.index];
                switch (operation) {
                    .call => return null,
                    .move => |move| {
                        self.operation_site = move.site;
                        self.instructions = relocation.relocationInstructions(move.regions);
                    },
                    .invalidate => |invalidate| {
                        self.operation_site = invalidate.site;
                        self.instructions = relocation.invalidationInstructions(invalidate.region);
                    },
                }
                self.index += 1;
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
            try self.sites.append(allocator, .{ .operation = self.operation_site, .call = null, .step = step });
            return @enumFromInt(origin);
        }
    };

    const CallDiagnostics = struct {
        sites: *std.ArrayList(DiagnosticSite),
        call: Site,

        fn resolve(raw: *anyopaque, allocator: std.mem.Allocator, origin: DiagnosticId) anyerror!DiagnosticId {
            const self: *CallDiagnostics = @ptrCast(@alignCast(raw));
            var site = self.sites.items[@intFromEnum(origin)];
            if (site.call != null) return origin;
            site.call = self.call;
            const bound = std.math.cast(u32, self.sites.items.len) orelse return error.GraphTooLarge;
            try self.sites.append(allocator, site);
            return @enumFromInt(bound);
        }
    };

    fn bindCall(allocator: std.mem.Allocator, effect: *const EffectSummary, prefix: ?*const EffectSummary, mapping: []const relocation.Region, ports: []const Property, call_site: ?Site, sites: *std.ArrayList(DiagnosticSite)) !EffectSummary {
        const width = try std.math.mul(usize, mapping.len, 3);
        if (width == ports.len) identity: {
            for (mapping, 0..) |region, index|
                if (@intFromEnum(region) != index) break :identity;
            if (call_site != null) {
                for (effect.checks.items) |check|
                    if (sites.items[@intFromEnum(check.origin.?)].call == null) break :identity;
            }
            return if (prefix) |prior| prior.then(allocator, effect) else effect.share();
        }

        var inline_binding: [24]u32 = undefined;
        const binding = if (width <= inline_binding.len) inline_binding[0..width] else try allocator.alloc(u32, width);
        defer if (width > inline_binding.len) allocator.free(binding);
        for (mapping, 0..) |region, index| {
            const start = try std.math.mul(u32, @intFromEnum(region), 3);
            binding[index * 3 ..][0..3].* = .{ start, try std.math.add(u32, start, 1), try std.math.add(u32, start, 2) };
        }
        var context: CallDiagnostics = undefined;
        const diagnostics: ?EffectSummary.DiagnosticBinding = if (call_site) |site| bind: {
            context = .{ .sites = sites, .call = site };
            break :bind .{ .context = &context, .resolve = CallDiagnostics.resolve };
        } else null;
        return effect.composeBound(allocator, ports, binding, prefix, diagnostics);
    }

    fn deinitCache(allocator: std.mem.Allocator, cache: *Cache) void {
        var entries = cache.valueIterator();
        while (entries.next()) |entry| entry.deinit(allocator);
        cache.deinit(allocator);
    }

    fn publishCached(allocator: std.mem.Allocator, summary: *const relocation.RelocationSummary, sites: *std.ArrayList(DiagnosticSite), cache: *Cache, lowering: ?*relocation.RelocationSummaries) anyerror!EffectSummary {
        if (cache.get(summary)) |effect| return effect;
        var compiled = try compile(allocator, summary, sites, cache, lowering);
        errdefer compiled.deinit(allocator);
        try cache.put(allocator, summary, compiled);
        if (lowering) |owner| owner.releaseBody(summary.function.?);
        return compiled;
    }

    fn compile(allocator: std.mem.Allocator, summary: *const relocation.RelocationSummary, sites: *std.ArrayList(DiagnosticSite), cache: *Cache, lowering: ?*relocation.RelocationSummaries) anyerror!EffectSummary {
        const ports = try allocator.alloc(Property, try std.math.mul(usize, summary.formals.len, 3));
        defer allocator.free(ports);
        for (0..summary.formals.len) |region| {
            const id = std.math.cast(u32, region) orelse return error.InvalidInterface;
            ports[region * 3 ..][0..3].* = .{
                .{ .region = id, .kind = .occupancy },
                .{ .region = id, .kind = .authority },
                .{ .region = id, .kind = .generation },
            };
        }
        var result: ?EffectSummary = null;
        errdefer if (result) |*effect| effect.deinit(allocator);
        var index: usize = 0;
        while (index < summary.operations.items.len) {
            if (result) |effect| {
                if (effect.outputs.items.len != ports.len) break;
            }
            var next = switch (summary.operations.items[index]) {
                .move, .invalidate => move: {
                    var stream: MoveStream = .{
                        .summary = summary,
                        .sites = sites,
                        .index = index,
                    };
                    const effect = try EffectSummary.publishInstructions(allocator, ports, &stream);
                    index = stream.index;
                    break :move effect;
                },
                .call => |call| {
                    index += 1;
                    const callee = try publishCached(allocator, call.summary, sites, cache, lowering);
                    const bound = try bindCall(allocator, &callee, if (result) |*prefix| prefix else null, call.mapping, ports, call.site, sites);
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
        const input = try allocator.alloc(EffectSummary.Value, width);
        defer allocator.free(input);
        const output = try allocator.alloc(EffectSummary.Value, width);
        defer allocator.free(output);
        for (0..formals) |formal| {
            const region = if (regions) |bindings| @intFromEnum(bindings[formal]) else @as(u32, @intCast(formal));
            if (region >= occupancy.len) return error.InvalidInterface;
            @memset(mapping[formal * 3 ..][0..3], region);
            input[formal * 3 ..][0..3].* = .{
                .{ .boolean = occupancy[region] },
                .{ .boolean = writable[region] },
                .{ .generation = .{ .invocation = 0, .name = region } },
            };
        }
        switch (self.effect.execute(mapping, input, output, 1)) {
            .failure => |diagnostic| return diagnostic,
            .disabled => unreachable,
            .normal => {},
        }
        for (0..formals) |formal| {
            const region = mapping[formal * 3];
            occupancy[region] = output[formal * 3].boolean;
            const generation = formal * 3 + 2;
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
    try std.testing.expect(retained[0] <= retained[1]);
    try std.testing.expectEqual(retained[1], retained[2]);
    try std.testing.expectEqual(retained[1], retained[3]);
}
