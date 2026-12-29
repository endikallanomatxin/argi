//! Real-core source tests. Each check owns a compilation region, like the CLI;
//! sources and immutable module snapshots have separate, explicitly checked owners.
const std = @import("std");
const FunctionEffects = @import("safety/function_effects.zig").FunctionEffects;
const sf = @import("../1_base/source_files.zig");
const diag = @import("../1_base/diagnostic.zig");
const frontend = @import("../0_commands/frontend_pipeline.zig");
const vm = @import("../execution/vm.zig");
const lower = @import("../5_codegen/bytecode/lower.zig");
const bytecode = @import("../5_codegen/bytecode/bytecode.zig");

pub const ExpectedDiagnostic = struct {
    message: []const u8,
    kind: diag.Kind = .semantic,
    origin: sf.SourceFile.Origin = .user,
    file: ?[]const u8 = null,
    marker: ?[]const u8 = null,
    exact: bool = false,
    forbidden: []const []const u8 = &.{},
    no_syntax_noise: bool = true,
};

const GraphCheck = *const fn (*const @import("global/graph.zig").GlobalSemanticGraph) anyerror!void;

pub const Case = struct {
    name: []const u8,
    /// Paths are relative to this case's module root. Every supplied source is user code.
    files: []const sf.SourceFile,
    diagnostic: ?ExpectedDiagnostic = null,
    check_graph: ?GraphCheck = null,
};

pub const Stats = struct { cache_hits: usize, cache_misses: usize };

/// One explicit test-group lifetime; no process-global cache or semantic state.
/// The cache owns canonical module snapshots only, never a previous GlobalSG.
pub const Environment = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    core: std.array_list.Managed(sf.SourceFile),
    cache: frontend.cache.ModuleCache,

    pub fn init(allocator: std.mem.Allocator, io: std.Io) !Environment {
        // Internal tests must use the checkout being tested, not a stale installed core.
        const checkout = try std.fs.path.resolve(allocator, &.{"core"});
        defer allocator.free(checkout);
        const selected = try sf.resolveToolCoreDir(&allocator, io, .{});
        defer allocator.free(selected);
        if (!std.mem.eql(u8, checkout, selected)) return error.UnexpectedTestCore;
        return .{
            .allocator = allocator,
            .io = io,
            .core = try sf.collectCoreWithOptions(&allocator, io, .{}),
            .cache = frontend.cache.ModuleCache.init(allocator, .{}),
        };
    }

    pub fn deinit(self: *Environment) void {
        self.cache.deinit();
        sf.freeList(&self.allocator, &self.core);
        self.* = undefined;
    }

    /// Install a test-only declaration in this environment's private core.
    /// The source and its replacement have the same owning allocator.
    fn extendCore(self: *Environment, suffix: []const u8, extra: []const u8) !void {
        for (self.core.items) |*file| {
            if (!std.mem.endsWith(u8, file.path, suffix)) continue;
            const source = try std.mem.concat(self.allocator, u8, &.{ file.code, "\n", extra });
            self.allocator.free(file.code);
            file.code = source;
            return;
        }
        return error.MissingCoreSource;
    }

    pub fn check(self: *Environment, case: Case) !Stats {
        return self.checkWithExecution(case, null);
    }

    /// Execute a checked source case against real core without emitting or linking native code.
    pub fn execute(self: *Environment, case: Case, limits: vm.Limits) !i128 {
        if (case.diagnostic != null) return error.InvalidExecutionCase;
        var result: i128 = undefined;
        _ = try self.checkWithExecution(case, .{ .limits = limits, .result = &result });
        return result;
    }

    const Execution = struct { limits: vm.Limits, result: *i128 };

    fn checkWithExecution(self: *Environment, case: Case, execution: ?Execution) !Stats {
        errdefer std.debug.print("real-core source case: {s}\n", .{case.name});
        const a = self.allocator;
        const root = try std.fs.path.resolve(a, &.{ "frontend_test_cases", case.name });
        defer a.free(root);
        var files: std.ArrayList(sf.SourceFile) = .empty;
        defer files.deinit(a);
        try files.appendSlice(a, self.core.items);
        const user_start = files.items.len;
        defer for (files.items[user_start..]) |file| a.free(file.path);
        for (case.files) |file| {
            if (file.origin != .user) return error.InvalidTestSourceOrigin;
            const path = try std.fs.path.resolve(a, &.{ root, file.path });
            errdefer a.free(path);
            try files.append(a, .{ .path = path, .code = file.code });
        }
        return self.run(a, files.items, root, case.diagnostic, execution, case.check_graph);
    }

    /// Use the ordinary source collector, including import discovery and core origins.
    /// Case buffers and compilation work belong to the caller; cached modules belong to self.
    pub fn checkModule(self: *Environment, allocator: std.mem.Allocator, directory: []const u8, expected: ?ExpectedDiagnostic) !Stats {
        return self.inspectModule(allocator, directory, expected, null, null);
    }

    pub fn inspectModule(self: *Environment, allocator: std.mem.Allocator, directory: []const u8, expected: ?ExpectedDiagnostic, execution: ?Execution, check_graph: ?GraphCheck) !Stats {
        errdefer std.debug.print("real-core module case: {s}\n", .{directory});
        const root = try std.fs.path.resolve(allocator, &.{directory});
        defer allocator.free(root);
        var files = try sf.collectModuleWithOptions(&allocator, self.io, .{ .source_overrides = self.core.items }, root);
        defer sf.freeList(&allocator, &files);
        return self.run(allocator, files.items, root, expected, execution, check_graph);
    }

    fn run(self: *Environment, a: std.mem.Allocator, files: []const sf.SourceFile, root: []const u8, expected_diagnostic: ?ExpectedDiagnostic, execution: ?Execution, check_graph: ?GraphCheck) !Stats {
        // Keep the checker outside the frontend arena so the test allocator
        // can detect leaked publications and scratch on either outcome.
        var invocation = std.heap.ArenaAllocator.init(a);
        defer invocation.deinit();
        const work = invocation.allocator();
        var diagnostics = try diag.Diagnostics.init(&work, files);
        defer diagnostics.deinit();
        var pipeline = frontend.FrontendPipeline.init(work, self.io, &diagnostics, .{
            .entry_module_dir = root,
            .module_cache = &self.cache,
            .safety_allocator = a,
        });
        defer pipeline.deinit();
        var failure: ?anyerror = null;
        const graph = pipeline.semantizeGlobalFiles(files) catch |err| blk: {
            if (err == error.OutOfMemory) return err;
            failure = err;
            break :blk null;
        };
        if (expected_diagnostic) |expected| {
            try std.testing.expect(failure != null);
            for (diagnostics.list.items) |item| {
                if (expected.no_syntax_noise and expected.kind != .syntax) try std.testing.expect(item.kind != .syntax);
                for (expected.forbidden) |noise| try std.testing.expect(std.mem.indexOf(u8, item.msg, noise) == null);
            }
            const found = try matchesDiagnostic(a, &diagnostics, root, expected);
            if (!found) {
                for (diagnostics.list.items) |item| std.debug.print("{s}: {s}\n", .{ diagnostics.path(item.loc), item.msg });
                std.debug.print("frontend result: {?s}; expected diagnostic: {s}\n", .{ if (failure) |err| @errorName(err) else null, expected.message });
                return error.MissingExpectedDiagnostic;
            }
        } else {
            if (failure) |err| {
                for (diagnostics.list.items) |item| std.debug.print("{s}: {s}\n", .{ diagnostics.path(item.loc), item.msg });
                return err;
            }
            try std.testing.expectEqual(@as(usize, 0), diagnostics.list.items.len);
            try std.testing.expect(pipeline.safety_ctx != null);
        }
        if (check_graph) |inspect| {
            // A rejected entry can still have a completed semantic graph.
            if (pipeline.safety_ctx == null or pipeline.global_graph == null) return error.MissingGraph;
            try inspect(&pipeline.global_graph.?);
        }
        if (execution) |request| {
            const checked = graph orelse return error.MissingExecutionGraph;
            const entry = for (checked.functions.items, 0..) |function, index| {
                const declaration = checked.declarations.items[@intFromEnum(function.declaration)];
                if (std.mem.eql(u8, checked.text(checked.declarationSourceName(function.declaration)), "main") and
                    std.mem.eql(u8, std.fs.path.dirname(diagnostics.source_db.path(@enumFromInt(declaration.source.file_index))) orelse "", root)) break index;
            } else return error.MissingEntry;
            var compiler = try lower.Lower.init(work, checked, .{});
            compiler.annotations = &pipeline.safety_ctx.?.annotations;
            compiler.mode = .runtime;
            const program = try compiler.compile(@enumFromInt(entry));
            var executor = try vm.Vm.init(work, program, request.limits);
            defer executor.deinit();
            const result = try executor.run(@enumFromInt(entry), &.{});
            const function = checked.functions.items[entry];
            request.result.* = @import("../5_codegen/integer_arithmetic.zig").decode(result[0].integer, bytecode.integerBounds(checked, checked.fields.items[function.output.start].ty).?);
        }
        return .{ .cache_hits = pipeline.module_cache_hits, .cache_misses = pipeline.module_cache_misses };
    }
};

fn matchesDiagnostic(a: std.mem.Allocator, diagnostics: *const diag.Diagnostics, root: []const u8, expected: ExpectedDiagnostic) !bool {
    return for (diagnostics.list.items) |item| {
        const matches = if (expected.exact) std.mem.eql(u8, item.msg, expected.message) else std.mem.indexOf(u8, item.msg, expected.message) != null;
        if (!matches or item.kind != expected.kind) continue;
        const location = diagnostics.presentedLocation(item.loc);
        if (@intFromEnum(location.file) >= diagnostics.source_db.files.len) continue;
        const source = diagnostics.source_db.get(location.file);
        if (source.origin != expected.origin) continue;
        const path = source.path;
        if (expected.file) |relative| {
            const wanted = try std.fs.path.resolve(a, &.{ root, relative });
            defer a.free(wanted);
            const actual = try std.fs.path.resolve(a, &.{path});
            defer a.free(actual);
            if (!std.mem.eql(u8, wanted, actual)) continue;
        }
        if (expected.marker) |marker| {
            const offset = std.mem.indexOf(u8, source.source, marker) orelse return error.InvalidTestMarker;
            if (offset != location.offset) continue;
        }
        break true;
    } else false;
}

test "frontend diagnostic matching checks all candidate locations and source origins" {
    var messages = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer messages.deinit();
    const a = messages.allocator();
    const files = [_]sf.SourceFile{.{ .path = "case/main.rg", .code = "first second" }};
    var diagnostics = try diag.Diagnostics.init(&a, &files);
    defer diagnostics.deinit();
    const file = diagnostics.source_db.fileId(0);
    try diagnostics.add(.{ .file = file, .offset = 0 }, .semantic, "same diagnostic", .{});
    try diagnostics.add(.{ .file = file, .offset = 6 }, .semantic, "same diagnostic", .{});
    try std.testing.expect(try matchesDiagnostic(std.testing.allocator, &diagnostics, "case", .{
        .message = "same diagnostic",
        .file = "main.rg",
        .marker = "second",
    }));
    try std.testing.expect(!try matchesDiagnostic(std.testing.allocator, &diagnostics, "case", .{
        .message = "same diagnostic",
        .origin = .bundled_core,
    }));
}

test "compositional safety preserves argument reads at ordinary range checks" {
    const a = std.testing.allocator;
    var environment = try Environment.init(a, std.testing.io);
    defer environment.deinit();
    const file = for (environment.core.items) |*candidate| {
        if (std.mem.endsWith(u8, candidate.path, "/heap_allocation/RawPointer.rg")) break candidate;
    } else return error.MissingCoreRawPointer;
    const original = file.code;
    const source = try std.mem.concat(a, u8, &.{
        original,
        \\
        \\effect_test_range_guard := (.address: &UIntNative) -> () {
        \\    _require_disjoint_byte_ranges(.first = address&, .first_size = 0, .second = 1, .second_size = 8)
        \\    _require_disjoint_byte_ranges(.first = 1, .first_size = 8, .second = address&, .second_size = 0)
        \\    _require_disjoint_byte_ranges(.first = address&, .first_size = 2, .second = 4, .second_size = 2)
        \\}
        \\
        ,
    });
    defer a.free(source);
    file.code = source;
    defer file.code = original;
    // Empty ranges may lie inside another range. The last call checks
    // adjacency, partial overlap in both orders and coincident starts.
    inline for (2..7) |start| {
        const address = std.fmt.comptimePrint("{d}", .{start});
        const result = environment.execute(.{
            .name = "range_guard_" ++ address,
            .files = &.{.{ .path = "main.rg", .code = "main := () -> (.status_code: Int32 = 0) {\n    address: UIntNative = " ++ address ++ "\n    effect_test_range_guard(&address)\n}" }},
        }, .{});
        if (start > 2 and start < 6) {
            try std.testing.expectError(error.ExecutionAborted, result);
        } else try std.testing.expectEqual(@as(i128, 0), try result);
    }
    _ = try environment.check(.{
        .name = "ordinary_range_guard_effect",
        .files = &.{.{ .path = "main.rg", .code =
        \\main := () -> () {
        \\    address: UIntNative = 0
        \\    effect_test_range_guard(&address)
        \\}
        }},
        .check_graph = struct {
            fn check(graph: *const @import("global/graph.zig").GlobalSemanticGraph) !void {
                const Effect = @import("safety/effect_summary.zig").EffectSummary;
                const id = for (graph.functions.items, 0..) |function, index| {
                    if (function.body != null and std.mem.eql(u8, graph.text(graph.declarationSourceName(function.declaration)), "effect_test_range_guard"))
                        break @as(@import("global/graph.zig").GlobalFunctionId, @enumFromInt(index));
                } else return error.MissingEffectFunction;
                var publisher = FunctionEffects.Publisher.init(std.testing.allocator, graph);
                defer publisher.deinit();
                const publication = try publisher.inferFlow(id);
                try std.testing.expectEqual(@as(usize, 1), publication.effects.effects.items.len);
                const effect = &publication.effects.effects.items[0];
                const generation: Effect.Value = .{ .generation = .{ .invocation = 0, .name = 0 } };
                var entry: [7]Effect.Value = .{ .{ .boolean = true }, .{ .boolean = false }, generation, .{ .custody = null }, generation, .{ .boolean = true }, .{ .boolean = true } };
                var output: [7]Effect.Value = undefined;
                const regions = [_]u32{0} ** entry.len;
                try std.testing.expectEqual(Effect.Outcome.normal, try effect.executeChecked(std.testing.allocator, &regions, &entry, &output, 1));
                try std.testing.expectEqualDeep(entry, output);
                entry[6] = .{ .boolean = false };
                switch (try effect.executeChecked(std.testing.allocator, &regions, &entry, &output, 1)) {
                    .failure => |diagnostic| try std.testing.expectEqual(FunctionEffects.DiagnosticSite.read_backing_step, publication.diagnostic_sites[@intFromEnum(diagnostic)].step),
                    else => return error.AcceptedExpiredArgument,
                }
            }
        }.check,
    });
}

test "cleanup projections of an unresolved field reach the original type diagnostic" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    _ = try environment.check(.{
        .name = "unresolved_cleanup_field",
        .files = &.{.{ .path = "main.rg", .code =
        \\Views := ()
        \\implement Deinit#(Views) (.deinit = (.self: $&Views) -> () {})
        \\Pair := (.views: Views, .number: UInt32)
        \\make := () -> (.result: Pair) { result = (.views = (), .number = 3) }
        \\main := () -> () { item ::= make() }
        }},
        .diagnostic = .{ .message = "cannot infer the array type of 'Views'" },
    });
}

test "safety checks discarded and unused typed slots" {
    const a = std.testing.allocator;
    var environment = try Environment.init(a, std.testing.io);
    defer environment.deinit();
    const file = for (environment.core.items) |*candidate| {
        if (std.mem.endsWith(u8, candidate.path, "/heap_allocation/RawPointer.rg")) break candidate;
    } else return error.MissingCoreRawPointer;
    const original = file.code;
    const source = try std.mem.concat(a, u8, &.{
        original,
        \\
        \\effect_test_discard_slot := (.allocation: &Allocation, .raw: RawPointer#(.t: UIntNative), .anchor: &Any) -> () {
        \\    trusted_establish_allocation_slot#(.t: UIntNative)(.allocation = allocation, .slot = raw, .anchor = anchor, .index = ..none)
        \\}
        \\
        \\effect_test_unused_slot := (.allocation: &Allocation, .raw: RawPointer#(.t: UIntNative), .anchor: &Any) -> () {
        \\    unused := trusted_establish_allocation_slot#(.t: UIntNative)(.allocation = allocation, .slot = raw, .anchor = anchor, .index = ..none).reference
        \\}
        \\
        ,
    });
    defer a.free(source);
    file.code = source;
    defer file.code = original;
    _ = try environment.check(.{
        .name = "unused_typed_slot_effect",
        .files = &.{.{ .path = "main.rg", .code =
        \\main := () -> () {
        \\    assume ffi ::= $&ForeignFunctionInterface()
        \\    allocator ::= CAllocator(.ffi = ffi)
        \\    first ::= allocate_bytes(.self = $&allocator, .size = 8, .alignment = 8)
        \\    match first {
        \\        ..error _ { abort }
        \\        ..ok ~left {
        \\            handle := allocation_slot#(.t: UIntNative)(.allocation = &left, .index = 0).slot
        \\            raw := raw_pointer#(.t: UIntNative)(.address = uninit_slot_address(.slot = handle)).raw
        \\            effect_test_discard_slot(&left, raw, left.anchor)
        \\            effect_test_unused_slot(&left, raw, left.anchor)
        \\        }
        \\    }
        \\}
        }},
        .check_graph = struct {
            fn check(graph: *const @import("global/graph.zig").GlobalSemanticGraph) !void {
                const Effect = @import("safety/effect_summary.zig").EffectSummary;
                var publisher = FunctionEffects.Publisher.init(std.testing.allocator, graph);
                defer publisher.deinit();
                const generation: Effect.Value = .{ .generation = .{ .invocation = 0, .name = 0 } };
                for ([_][]const u8{ "effect_test_discard_slot", "effect_test_unused_slot" }) |name| {
                    const discard_slot = for (graph.functions.items, 0..) |function, index| {
                        if (function.body != null and std.mem.eql(u8, graph.text(graph.declarationSourceName(function.declaration)), name))
                            break @as(@import("global/graph.zig").GlobalFunctionId, @enumFromInt(index));
                    } else return error.MissingEffectFunction;
                    const discarded = try publisher.inferFlow(discard_slot);
                    try std.testing.expectEqual(@as(usize, 0), discarded.outputs.len);
                    try std.testing.expectEqual(@as(usize, 1), discarded.effects.effects.items.len);
                    const slot_effect = &discarded.effects.effects.items[0];
                    try std.testing.expectEqual(@as(usize, 6), slot_effect.checks.items.len);
                    var slot_entry: [14]Effect.Value = undefined;
                    var slot_output: [14]Effect.Value = undefined;
                    var slot_regions: [14]u32 = undefined;
                    try std.testing.expectEqual(slot_entry.len, discarded.inputs.len);
                    var anchor_backing: ?usize = null;
                    for (discarded.inputs, &slot_entry, &slot_regions, 0..) |port, *value, *region, coordinate| {
                        region.* = port.property.region;
                        value.* = switch (port.property.kind) {
                            .generation, .generation_snapshot => generation,
                            .custody => .{ .custody = null },
                            .backing_valid, .read_authority, .occupancy => .{ .boolean = true },
                            else => .{ .boolean = false },
                        };
                        if (port.property.kind == .backing_valid and port.property.region == 1) anchor_backing = coordinate;
                    }
                    try std.testing.expectEqual(Effect.Outcome.normal, try slot_effect.executeChecked(std.testing.allocator, &slot_regions, &slot_entry, &slot_output, 1));
                    try std.testing.expectEqualDeep(slot_entry, slot_output);
                    slot_entry[anchor_backing orelse return error.MissingSlotObservation] = .{ .boolean = false };
                    switch (try slot_effect.executeChecked(std.testing.allocator, &slot_regions, &slot_entry, &slot_output, 1)) {
                        .failure => |diagnostic| try std.testing.expectEqual(FunctionEffects.DiagnosticSite.read_backing_step, discarded.diagnostic_sites[@intFromEnum(diagnostic)].step),
                        else => return error.AcceptedExpiredArgument,
                    }
                }
            }
        }.check,
    });
}

test "production compositional safety transports nonowning choice payloads through calls" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\read := (.input: ?&Int32) -> (.result: Int32) {
        \\    match input {
        \\        ..some item { result = item.value& }
        \\        ..none { result = 0 }
        \\    }
        \\}
        \\wrap := (.input: ?&Int32) -> (.result: Int32) { result = read(.input = input) }
        \\main := () -> (.status_code: Int32) {
    ;
    try std.testing.expectEqual(@as(i128, 42), try environment.execute(.{
        .name = "forward_some",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n" ++ (
            \\    number: Int32 = 42
            \\    status_code = wrap(.input = ..some(.value = &number))
            \\}
        ) }},
    }, .{}));
    try std.testing.expectEqual(@as(i128, 0), try environment.execute(.{
        .name = "forward_none",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n" ++ (
            \\    number: Int32 = 42
            \\    status_code = wrap(.input = ..none)
            \\}
        ) }},
    }, .{}));
    _ = try environment.check(.{
        .name = "forward_stale",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n" ++ (
            \\    number :: Int32 = 42
            \\    other :: Int32
            \\    old ::= &number
            \\    relocate(.source = $&number, .destination = $&other)
            \\    status_code = wrap(.input = ..some(.value = old))
            \\}
        ) }},
        .diagnostic = .{ .message = "reference observes an expired storage generation" },
    });
}

test "production compositional safety preserves observation snapshots and absence in copied choice results" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\wrap := (.input: ?&Int32) -> (.result: ?&Int32) { result = input }
        \\read := (.input: ?&Int32) -> (.result: Int32) {
        \\    match input { ..some item { result = item.value& } ..none { result = 0 } }
        \\}
        \\main := () -> (.status_code: Int32) {
        \\    number :: Int32 = 42
        \\    saved: ?&Int32 =
    ;
    const nested = "forward := (.p: &Int32) -> (.q: &Int32) { q = p }\n" ++ prefix ++
        " ..some(.value = forward(.p = &number).q)\n    copied ::= saved\n";
    const some = prefix ++ " ..some(.value = &number)\n    copied ::= saved\n";
    const none = prefix ++ " ..none\n    copied ::= saved\n";
    const suffix =
        \\    returned ::= wrap(.input = copied)
        \\    status_code = read(.input = returned)
        \\}
    ;
    try std.testing.expectEqual(@as(i128, 42), try environment.execute(.{
        .name = "nested_call_some",
        .files = &.{.{ .path = "main.rg", .code = nested ++ suffix }},
    }, .{}));
    _ = try environment.check(.{
        .name = "nested_call_stale",
        .files = &.{.{ .path = "main.rg", .code = nested ++
            "    other :: Int32\n    relocate(.source = $&number, .destination = $&other)\n" ++ suffix }},
        .diagnostic = .{ .message = "reference observes an expired storage generation" },
    });
    try std.testing.expectEqual(@as(i128, 42), try environment.execute(.{
        .name = "stored_some",
        .files = &.{.{ .path = "main.rg", .code = some ++ suffix }},
    }, .{}));
    try std.testing.expectEqual(@as(i128, 0), try environment.execute(.{
        .name = "stored_none",
        .files = &.{.{ .path = "main.rg", .code = none ++ suffix }},
    }, .{}));
    _ = try environment.check(.{
        .name = "stored_stale",
        .files = &.{.{ .path = "main.rg", .code = some ++ (
            \\    other :: Int32
            \\    relocate(.source = $&number, .destination = $&other)
        ) ++ "\n" ++ suffix }},
        .diagnostic = .{ .message = "reference observes an expired storage generation" },
    });
}

test "production compositional safety follows the captured receiver through copies of a Virtual input" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\run := (.provider: Virtual#(Allocator)) -> () {
        \\    snapshot := provider
        \\    active ::= snapshot
        \\    i :: UIntNative = 0
        \\    while i < 10000 {
        \\        attempt ::= allocate#(.t: UIntNative)(.self = $&active, .count = 4)
        \\        match attempt {
        \\            ..error _ {}
        \\            ..ok ~owner {}
        \\        }
        \\        i = i + 1
        \\    }
        \\}
        \\main := () -> () {
        \\    ffi ::= ForeignFunctionInterface()
        \\    heap :: CAllocator = (.ffi = $&ffi)
        \\    provider ::= Virtual#(Allocator)($&heap)
    ;
    const suffix =
        \\    run(.provider = provider)
        \\}
    ;
    _ = try environment.check(.{
        .name = "typed_virtual_input",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n" ++ suffix }},
    });
    _ = try environment.check(.{
        .name = "expired_hidden_receiver_dependency",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n" ++ (
            \\    other :: ForeignFunctionInterface
            \\    relocate(.source = $&ffi, .destination = $&other)
        ) ++ "\n" ++ suffix }},
        .diagnostic = .{ .origin = .bundled_core, .message = "reference observes an expired storage generation" },
    });
}

test "production compositional safety checks byte reservations across both result variants" {
    const allocator = std.testing.allocator;
    var environment = try Environment.init(allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\inspect := (.owner: &Allocation) -> (.size: UIntNative) { size = owner&.size }
        \\main := () -> () {
        \\    ffi ::= ForeignFunctionInterface()
        \\    heap :: CAllocator = (.ffi = $&ffi)
        \\    i :: UIntNative = 0
        \\    while i < 10000 {
        \\        attempt ::= allocate_bytes(.self = $&heap, .size = 32, .alignment = 8)
        \\        match attempt {
    ;
    const suffix =
        \\        }
        \\        i = i + 1
        \\    }
        \\}
    ;
    _ = try environment.check(.{
        .name = "checked_heap_loop",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n" ++ (
            \\            ..error _ {}
            \\            ..ok ~owner { size ::= inspect(.owner = &owner) }
        ) ++ "\n" ++ suffix }},
    });
    _ = try environment.check(.{
        .name = "borrow_moved_reservation",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n" ++ (
            \\            ..error _ {}
            \\            ..ok ~owner { moved ::= ~owner; size ::= inspect(.owner = &owner) }
        ) ++ "\n" ++ suffix }},
        .diagnostic = .{ .message = "cannot read an uninitialized value" },
    });
    _ = try environment.check(.{
        .name = "reuse_result_after_moving_plain_payload",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n" ++ (
            \\            ..error ~failure { match attempt { ..error _ {} ..ok ~owner {} } }
            \\            ..ok ~owner {}
        ) ++ "\n" ++ suffix }},
        .diagnostic = .{ .message = "cannot read an uninitialized value" },
    });
}

test "production compositional safety inherits a lifetime without selecting the parent storage" {
    const allocator = std.testing.allocator;
    var environment = try Environment.init(allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\derive := (.parent: &Any, .address: UIntNative) -> (.result: $&UInt8) {
        \\    raw ::= raw_pointer#(.t: UInt8)(.address = address).raw
        \\    result = trusted_establish_inherited_reference#(.t: UInt8)(.raw = raw, .root = parent).reference
        \\}
        \\main := () -> () {
        \\    ffi ::= ForeignFunctionInterface()
        \\    heap :: CAllocator = (.ffi = $&ffi)
        \\    attempt ::= Allocator#(CAllocator).allocate(.self = $&heap, .size = 32, .alignment = 8)
        \\    match attempt {
        \\        ..error _ {}
        \\        ..ok ~owner {
        \\            parent :: UInt8 = 0
        \\            borrowed ::= derive(.parent = erase_reference#(UInt8)(.base = &parent).reference, .address = owner.data.address).result
    ;
    const suffix = "\n        }\n    }\n}";
    _ = try environment.check(.{
        .name = "inherit_heap_address",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ suffix }},
    });
    _ = try environment.check(.{
        .name = "inherit_expired_generation",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n" ++ (
            \\            other :: UInt8
            \\            relocate(.source = $&parent, .destination = $&other)
            \\            read ::= borrowed&
        ) ++ suffix }},
        .diagnostic = .{ .message = "reference observes an expired storage generation" },
    });
    _ = try environment.check(.{
        .name = "inherit_without_parent_authority",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n            borrowed& = 1" ++ suffix }},
        .diagnostic = .{ .message = "without a distinct storage target" },
    });
}

test "production compositional safety distinguishes projected reads from escaping storage identity" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    try std.testing.expectEqual(@as(i128, 42), try environment.execute(.{
        .name = "projected_read_constructed_result",
        .files = &.{.{ .path = "main.rg", .code =
        \\Handle := (.raw: RawPointer#(UInt8), .index: UIntNative)
        \\Part := (.index: UIntNative)
        \\Box := (.part: Part, .other: UIntNative)
        \\pack := (.source: &Part) -> (.slot: Handle) {
        \\    slot = (.raw = raw_pointer#(.t: UInt8)(.address = 16).raw, .index = source&.index)
        \\}
        \\read := (.box: &Box) -> (.result: UIntNative) {
        \\    slot ::= ~pack(.source = &box&.part)
        \\    result = slot.index
        \\}
        \\main := () -> (.status_code: Int32) {
        \\    box: Box = (.part = (.index = 42), .other = 3)
        \\    value ::= read(.box = &box)
        \\    if value == 42 { status_code = 42 } else { status_code = 0 }
        \\}
        }},
    }, .{}));
    // Forwarding a read-only footprint is valid. It can neither outlive
    // the containing place nor stand in for its exact identity on a move.
    const forward =
        \\Part := (.index: UIntNative)
        \\Box := (.part: Part, .other: UIntNative)
        \\forward := (.p: &Part) -> (.r: &Part) { r = p }
        \\select := (.box: &Box) -> (.result: &Part) {
        \\    selected ::= forward(.p = &box&.part)
        \\    result = selected
        \\}
        \\main := () -> (.status_code: Int32 = 0) {
        \\    box :: Box = (.part = (.index = 42), .other = 3)
        \\    selected ::= select(.box = &box)
    ;
    const read = "\n    if selected&.index != 42 { abort }\n}";
    try std.testing.expectEqual(@as(i128, 0), try environment.execute(.{
        .name = "projected_reference_forward",
        .files = &.{.{ .path = "main.rg", .code = forward ++ read }},
    }, .{}));
    _ = try environment.check(.{
        .name = "projected_reference_escape",
        .files = &.{.{ .path = "main.rg", .code = forward ++ "\n    spare :: Box\n    relocate($&box, $&spare)" ++ read }},
        .diagnostic = .{ .message = "reference observes an expired storage generation", .marker = "index != 42" },
    });
    _ = try environment.check(.{
        .name = "projected_reference_cannot_consume_container",
        .files = &.{.{ .path = "main.rg", .code =
        \\Part := (.index: UIntNative)
        \\Box := (.part: Part, .other: UIntNative)
        \\forward := (.p: $&Part) -> (.r: $&Part) { r = p }
        \\select := (.box: $&Box) -> (.result: $&Part) { result = forward(.p = $&box&.part) }
        \\main := () -> () {
        \\    box :: Box = (.part = (.index = 42), .other = 3)
        \\    part :: Part
        \\    selected ::= select(.box = $&box)
        \\    relocate(selected, $&part)
        \\    if box.part.index != 42 { abort }
        \\}
        }},
        .diagnostic = .{ .message = "without a distinct storage target" },
    });
}

test "compositional publication retains exactly the storage reachable through the returned owner" {
    const allocator = std.testing.allocator;
    inline for (.{ "first", "second", "both" }) |kept| {
        var environment = try Environment.init(allocator, std.testing.io);
        defer environment.deinit();
        const both = comptime std.mem.eql(u8, kept, "both");
        const local = if (comptime std.mem.eql(u8, kept, "first")) "second" else "first";
        const export_owner = if (both)
            "    owner = (.handle = first, .other = second)\n"
        else
            "    _retire_storage(.storage = " ++ local ++ ")\n    owner = (.handle = " ++ kept ++ ", .other = " ++ kept ++ ")\n";
        const source = (
            \\TestLease := (.handle: RawPointer#(UInt8), .other: RawPointer#(UInt8))
            \\implement Deinit#(TestLease) (.deinit = (.self: $&TestLease) -> () {})
            \\test_pick := (.ffi: $&ForeignFunctionInterface, .root: &Any) -> (.owner: TestLease) {
            \\    a ::= _acquire_zeroed_c_heap(.alignment = 8, .size = 8, .ffi = ffi).address
            \\    if a == 0 { abort }
            \\    first ::= _establish_storage(.address = a, .extent = 8, .size = 4, .alignment = 4, .root = root).raw
            \\    b ::= _acquire_zeroed_c_heap(.alignment = 8, .size = 8, .ffi = ffi).address
            \\    if b == 0 { abort }
            \\    second ::= _establish_storage(.address = b, .extent = 8, .size = 4, .alignment = 4, .root = root).raw
            \\
        ) ++ export_owner ++ "}\n" ++ (
            \\test_forward_lease := (.ffi: $&ForeignFunctionInterface, .root: &Any) -> (.owner: TestLease) {
            \\    owner = test_pick(.ffi = ffi, .root = root)
            \\}
            \\test_release := (.ffi: $&ForeignFunctionInterface, .root: &Any, .twice: Bool) -> () {
            \\    lease ::= test_forward_lease(.ffi = ffi, .root = root)
            \\    _retire_storage(.storage = lease.handle)
            \\
        ) ++ (if (both) "    _retire_storage(.storage = lease.other)\n" else "") ++
            \\    if twice { _retire_storage(.storage = lease.other) }
            \\}
        ;
        try environment.extendCore("/heap_allocation/AcquiredStorage.rg", source);
        inline for (.{ "false", "true" }) |twice| {
            _ = try environment.check(.{
                .name = "export_" ++ kept ++ "_" ++ twice,
                .files = &.{.{ .path = "main.rg", .code = (
                    \\main := () -> () {
                    \\    ffi ::= ForeignFunctionInterface()
                    \\    parent: UInt8 = 0
                    \\    test_release(.ffi = $&ffi, .root = erase_reference#(UInt8)(.base = &parent).reference, .twice =
                ) ++ twice ++ ")\n}" }},
                .diagnostic = if (comptime std.mem.eql(u8, twice, "true"))
                    .{ .origin = .bundled_core, .message = "reference requires live backing storage", .marker = "_retire_storage(.storage = lease.other) }" }
                else
                    null,
            });
        }
    }
}

test "compositional receipt transfer follows the selected owner through results and calls" {
    const allocator = std.testing.allocator;
    inline for (.{ "~owner", "~view&", "~[$&owner]&", "test_forward_receipt(.value = ~owner)" }, 0..) |move, index| {
        var environment = try Environment.init(allocator, std.testing.io);
        defer environment.deinit();
        const source = (
            \\test_forward_receipt := (.value: AcquiredStorage) -> (.result: AcquiredStorage) {
            \\    result = ~value
            \\}
            \\test_move_receipt := (.ffi: $&ForeignFunctionInterface) -> (.result: AcquiredStorage) {
            \\    address ::= _acquire_zeroed_c_heap(.alignment = 8, .size = 8, .ffi = ffi).address
            \\    if address == 0 { abort }
            \\    owner :: AcquiredStorage = (._receipt = (.address = address), ._size = 8, ._alignment = 8)
            \\    view ::= $&owner
            \\    result =
        ) ++ move ++ "\n}\n" ++
            \\test_use_receipt := (.ffi: $&ForeignFunctionInterface, .root: &Any, .twice: Bool) -> () {
            \\    selected ::= test_move_receipt(.ffi = ffi)
            \\    _require_storage_capability(.address = selected._receipt.address)
            \\    trusted_establish_inherited_storage(.address = selected._receipt.address, .root = root)
            \\    if twice { _require_storage_capability(.address = selected._receipt.address) }
            \\}
        ;
        try environment.extendCore("/heap_allocation/AcquiredStorage.rg", source);
        inline for (.{ "false", "true" }) |twice| {
            _ = try environment.check(.{
                .name = std.fmt.comptimePrint("transfer_receipt_{d}_{s}", .{ index, twice }),
                .files = &.{.{ .path = "main.rg", .code = (
                    \\main := () -> () {
                    \\    ffi ::= ForeignFunctionInterface()
                    \\    parent: UInt8 = 0
                    \\    test_use_receipt(.ffi = $&ffi, .root = erase_reference#(UInt8)(.base = &parent).reference, .twice =
                ) ++ twice ++ ")\n}" }},
                .diagnostic = if (comptime std.mem.eql(u8, twice, "true"))
                    .{ .origin = .bundled_core, .message = "operation requires an available storage acquisition receipt", .marker = "_require_storage_capability(.address = selected._receipt.address) }" }
                else
                    null,
            });
        }
    }
}

test "compositional Virtual acquisition rejects a receipt spent on one returning path" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    try environment.extendCore("/heap_allocation/AcquiredStorage.rg",
        \\test_produce := (.ffi: $&ForeignFunctionInterface, .root: &Any, .spend: Bool) -> (.result: AcquiredStorage) {
        \\    address ::= _acquire_zeroed_c_heap(.alignment = 8, .size = 8, .ffi = ffi).address
        \\    if address == 0 { abort }
        \\    owner :: AcquiredStorage = (._receipt = (.address = address), ._size = 8, ._alignment = 8)
        \\    if spend { trusted_establish_inherited_storage(.address = owner._receipt.address, .root = root) }
        \\    result = ~owner
        \\}
    );
    const prefix =
        \\Source#(.T: Type): Contract = (
        \\    .produce: (.self: &T, .ffi: $&ForeignFunctionInterface, .root: &Any, .spend: Bool) -> (.result: AcquiredStorage) where {
        \\        reads(root)
    ;
    const method =
        \\    }
        \\)
        \\Producer := (.value: Int32)
        \\implement Source#(Producer) (
        \\    .produce = (.self: &Producer, .ffi: $&ForeignFunctionInterface, .root: &Any, .spend: Bool) -> (.result: AcquiredStorage) {
        \\        result = test_produce(ffi, root,
    ;
    const start =
        \\)
        \\    }
        \\)
        \\main := () -> () {
        \\    producer ::= Producer(1)
        \\    source ::= Virtual#(Source)(&producer)
    ;
    const suffix = start ++ "\n}";
    // A signature-only operation needs an explicit bound for the
    // grant. The erased caller has no body from which to recover it.
    _ = try environment.check(.{
        .name = "virtual_acquisition_missing_grant",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n        acquires(result)\n" ++ method ++ "false" ++ suffix }},
        .diagnostic = .{ .message = "cannot prove its declared access bounds" },
    });
    const bounded = prefix ++ "\n        writes(ffi)";
    const first_use = bounded ++ "\n        acquires(result)\n" ++ method ++ "false" ++ start ++ "\n" ++
        \\    ffi ::= ForeignFunctionInterface()
        \\    root ::= erase_reference#(ForeignFunctionInterface)(.base = &ffi).reference
        \\    storage ::= produce(&source, $&ffi, root, false)
        \\    release ::= Virtual#(Deallocator)($&ffi)
        \\    established ::= establish_allocation(.storage = ~storage, .size = 8, .alignment = 8, .deallocator = release, .anchor = root)
    ;
    _ = try environment.check(.{
        .name = "virtual_acquisition_single_use",
        .files = &.{.{ .path = "main.rg", .code = first_use ++ "\n}" }},
    });
    _ = try environment.check(.{
        .name = "virtual_acquisition_repeated_use",
        .files = &.{.{ .path = "main.rg", .code = first_use ++ "\n    again ::= establish_allocation(.storage = ~storage, .size = 4, .alignment = 8, .deallocator = release, .anchor = root)\n}" }},
        .diagnostic = .{ .message = "cannot move a value from an empty slot", .marker = "~storage, .size = 4" },
    });
    _ = try environment.check(.{
        .name = "virtual_acquisition_ownership_only",
        .files = &.{.{ .path = "main.rg", .code = bounded ++ "\n        owns(result)\n" ++ method ++ "false" ++ suffix }},
        .diagnostic = .{ .message = "requires acquires(output) on the selected outcome" },
    });
    inline for (.{ "false", "spend" }) |condition| {
        _ = try environment.check(.{
            .name = "virtual_acquisition_" ++ condition,
            .files = &.{.{ .path = "main.rg", .code = bounded ++ "\n        acquires(result)\n" ++ method ++ condition ++ suffix }},
            .diagnostic = if (comptime std.mem.eql(u8, condition, "spend"))
                .{ .message = "must prove acquires(output) returns one fresh acquisition receipt" }
            else
                null,
        });
    }
}

test "compositional receipt authority stays attached to the issued address" {
    const allocator = std.testing.allocator;
    inline for ([_]struct { []const u8, ?[]const u8 }{
        .{ "    owner._receipt.address = 123", "owner._receipt.address = 123" },
        .{ "    tamper_owner(.item = $&owner)", "item&._receipt.address = 123" },
        .{ "    forward(.item = $&owner)", "item&._receipt.address = 123" },
        .{ "    resize(.item = $&owner)", null },
    }, 0..) |edit, index| {
        var environment = try Environment.init(allocator, std.testing.io);
        defer environment.deinit();
        const source = (
            \\resize := (.item: $&AcquiredStorage) -> () { item&._size = 4 }
            \\forward := (.item: $&AcquiredStorage) -> () { tamper_owner(.item = item) }
            \\tamper_owner := (.item: $&AcquiredStorage) -> () { item&._receipt.address = 123 }
            \\test_rewrite := (.ffi: $&ForeignFunctionInterface) -> () {
            \\    address ::= _acquire_zeroed_c_heap(.alignment = 8, .size = 8, .ffi = ffi).address
            \\    if address == 0 { return }
            \\    owner :: AcquiredStorage = (._receipt = (.address = address), ._size = 8, ._alignment = 8)
            \\
        ) ++ edit[0] ++ "\n" ++
            \\    _require_storage_capability(.address = owner._receipt.address)
            \\    abort
            \\}
        ;
        try environment.extendCore("/heap_allocation/AcquiredStorage.rg", source);
        _ = try environment.check(.{
            .name = std.fmt.comptimePrint("rewrite_receipt_{d}", .{index}),
            .files = &.{.{ .path = "main.rg", .code =
            \\main := () -> () {
            \\    ffi ::= ForeignFunctionInterface()
            \\    test_rewrite(.ffi = $&ffi)
            \\}
            }},
            .diagnostic = if (comptime edit[1] != null) .{ .origin = .bundled_core, .message = "cannot overwrite an outstanding receipt", .marker = edit[1] } else null,
        });
    }
}

test "compositional safety checks deferred native acquisition outcomes" {
    const allocator = std.testing.allocator;
    var environment = try Environment.init(allocator, std.testing.io);
    defer environment.deinit();
    const core_file = for (environment.core.items) |*file| {
        if (std.mem.endsWith(u8, file.path, "/heap_allocation/AcquiredStorage.rg")) break file;
    } else return error.MissingCoreAcquiredStorage;
    const original = core_file.code;
    const extended = try std.mem.concat(allocator, u8, &.{
        original, "\n",
        \\PhysicalHandle := (.raw: RawPointer#(UInt8), .offset: UIntNative)
        \\test_pack_bits := (.address: UIntNative) -> (.handle: PhysicalHandle) {
        \\    handle = (.raw = raw_pointer#(.t: UInt8)(.address = address).raw, .offset = 0)
        \\}
        \\test_rebuilt_address := (.ffi: $&ForeignFunctionInterface, .root: &Any) -> () {
        \\    address ::= _acquire_zeroed_c_heap(.alignment = 8, .size = 8, .ffi = ffi).address
        \\    if address == 0 { return }
        \\    storage ::= _establish_storage(.address = address, .extent = 8, .size = 4, .alignment = 4, .root = root).raw
        \\    rebuilt ::= test_pack_bits(.address = address)
        \\    alias ::= rebuilt.raw
        \\    _retire_storage(.storage = alias)
        \\    _retire_storage(.storage = storage)
        \\}
        \\test_modified_address := (.ffi: $&ForeignFunctionInterface) -> () {
        \\    heap :: CAllocator = (.ffi = ffi)
        \\    attempt ::= Allocator#(CAllocator).allocate(.self = $&heap, .size = 32, .alignment = 8)
        \\    match attempt {
        \\        ..error _ {}
        \\        ..ok ~owner {
        \\            owner.data.address = owner.data.address + 1
        \\            _retire_storage(.storage = owner.data)
        \\        }
        \\    }
        \\}
        \\test_early_retirement := (.ffi: $&ForeignFunctionInterface) -> () {
        \\    heap :: CAllocator = (.ffi = ffi)
        \\    attempt ::= Allocator#(CAllocator).allocate(.self = $&heap, .size = 32, .alignment = 8)
        \\    match attempt {
        \\        ..error _ {}
        \\        ..ok ~owner {
        \\            owner._slot_extent = ..some(.value = _AllocationSlotExtent(.element_size = 8, .count = 4))
        \\            _retire_storage(.storage = owner._storage)
        \\        }
        \\    }
        \\}
        \\test_virtual_early_retirement := (.ffi: $&ForeignFunctionInterface) -> () {
        \\    heap :: CAllocator = (.ffi = ffi)
        \\    provider ::= Virtual#(Allocator)($&heap)
        \\    attempt ::= provider.allocate(.size = 32, .alignment = 8)
        \\    match attempt {
        \\        ..error _ {}
        \\        ..ok ~owner { _retire_storage(.storage = owner._storage) }
        \\    }
        \\}
        \\TestStorageOwner := (.pointer: RawPointer#(.t: UInt8), .alias: RawPointer#(.t: UInt8))
        \\implement Deinit#(TestStorageOwner) (
        \\    .deinit = (.self: $&TestStorageOwner) -> () {}
        \\)
        \\test_make_region := (.address: UIntNative, .root: &Any) -> (.owner: TestStorageOwner) {
        \\    raw ::= _establish_storage(.address = address, .extent = 8, .size = 4, .alignment = 4, .root = root).raw
        \\    owner = (.pointer = raw, .alias = raw)
        \\}
        \\test_try_region := (.ffi: $&ForeignFunctionInterface, .root: &Any) -> (.result: Errable#(TestStorageOwner, (..out_of_memory))) {
        \\    address ::= _acquire_zeroed_c_heap(.alignment = 8, .size = 8, .ffi = ffi).address
        \\    if address == 0 {
        \\        result = ..error(.reason = ..out_of_memory)
        \\        return
        \\    }
        \\    owner ::= test_make_region(.address = address, .root = root).owner
        \\    result = ..ok ~owner
        \\}
        \\test_export := (.ffi: $&ForeignFunctionInterface, .root: &Any, .twice: Bool) -> () {
        \\    attempt ::= test_try_region(.ffi = ffi, .root = root).result
        \\    match attempt {
        \\        ..error _ {}
        \\        ..ok ~owner {
        \\            _retire_storage(.storage = owner.pointer)
        \\            if twice { _retire_storage(.storage = owner.alias) }
        \\        }
        \\    }
        \\}
        \\TestRange := (.original: RawPointer#(UInt8))
        \\test_original := (.range: &TestRange) -> (.pointer: RawPointer#(UInt8)) {
        \\    pointer = range&.original
        \\}
        \\test_live := (.storage: RawPointer#(UInt8)) -> () { _require_live_storage(.storage = storage) }
        \\test_prepare_retired := (.ffi: $&ForeignFunctionInterface) -> () {
        \\    heap :: CAllocator = (.ffi = ffi)
        \\    attempt ::= allocate_bytes(.self = $&heap, .size = 512, .alignment = 8)
        \\    match attempt {
        \\        ..error _ {}
        \\        ..ok ~owner {
        \\            window ::= _storage_window(.allocation = &owner).window
        \\            deinit($&owner)
        \\            state ::= _prepare_storage_metadata#(.t: String)(.window = window).state
        \\        }
        \\    }
        \\}
        \\test_region := (.ffi: $&ForeignFunctionInterface, .root: &Any, .twice: Bool) -> () {
        \\    address ::= _acquire_zeroed_c_heap(.alignment = 8, .size = 8, .ffi = ffi).address
        \\    if address == 0 { return }
        \\    raw ::= _establish_storage(.address = address, .extent = 8, .size = 4, .alignment = 4, .root = root).raw
        \\    window: _StorageWindow = (
        \\        .base = raw, .extent = 8, .alignment = 4, .start = address, .length = 4,
        \\        .token = 0, .stride = 4, .count = 1
        \\    )
        \\    _require_window_range(.window = &window, .address = address, .size = 4, .alignment = 4)
        \\    range: TestRange = (.original = raw)
        \\    selected ::= test_original(.range = &range).pointer
        \\    _retire_storage(.storage = selected)
        \\    if twice { _require_window_range(.window = &window, .address = address, .size = 4, .alignment = 4) }
        \\}
        \\test_forward_release := (.provider: Virtual#(Deallocator)) -> (.result: Virtual#(Deallocator)) {
        \\    result = provider
        \\}
        \\test_region_loop := (.ffi: $&ForeignFunctionInterface, .root: &Any, .count: UIntNative) -> () {
        \\    heap :: CAllocator = (.ffi = ffi)
        \\    provider ::= Virtual#(Deallocator)($&heap)
        \\    release ::= test_forward_release(.provider = provider).result
        \\    i :: UIntNative = 0
        \\    while i < count {
        \\        address ::= _acquire_zeroed_c_heap(.alignment = 8, .size = 8, .ffi = ffi).address
        \\        if address == 0 { return }
        \\        raw ::= _establish_storage(.address = address, .extent = 8, .size = 8, .alignment = 8, .root = root).raw
        \\        test_live(.storage = raw)
        \\        _require_byte_subrange(.base = address, .extent = 8, .address = address + 2, .size = 4)
        \\        _retire_storage(.storage = raw)
        \\        release._deallocate(.data = raw, .size = 8, .alignment = 8)
        \\        i = i + 1
        \\    }
        \\}
        \\test_lost_region := (.ffi: $&ForeignFunctionInterface, .root: &Any) -> () {
        \\    address ::= _acquire_zeroed_c_heap(.alignment = 8, .size = 8, .ffi = ffi).address
        \\    if address == 0 { return }
        \\    _establish_storage(.address = address, .extent = 8, .size = 4, .alignment = 4, .root = root)
        \\}
        \\test_consume := (.address: UIntNative, .root: &Any) -> () {
        \\    trusted_establish_inherited_storage(.address = address, .root = root)
        \\}
        \\test_forward := (.root: &Any, .source: UIntNative) -> () {
        \\    test_consume(.address = source, .root = root)
        \\}
        \\test_pair := (.a: UIntNative, .b: UIntNative, .root: &Any) -> () {
        \\    test_consume(.address = a, .root = root)
        \\    test_consume(.address = b, .root = root)
        \\}
        \\test_alias := (.ffi: $&ForeignFunctionInterface, .root: &Any) -> () {
        \\    address ::= _acquire_zeroed_c_heap(.alignment = 8, .size = 8, .ffi = ffi).address
        \\    if address == 0 { return }
        \\    test_pair(.a = address, .b = address, .root = root)
        \\}
        \\test_attach := (.ffi: $&ForeignFunctionInterface, .root: &Any) -> () {
        \\    address ::= _acquire_zeroed_c_heap(.alignment = 8, .size = 8, .ffi = ffi).address
        \\    if address == 0 { return }
        \\    test_forward(.source = address, .root = root)
        \\}
        \\test_inherit := (.ffi: $&ForeignFunctionInterface, .root: &Any) -> (.raw: RawPointer#(UInt8)) {
        \\    address ::= _acquire_zeroed_c_heap(.alignment = 8, .size = 8, .ffi = ffi).address
        \\    if address == 0 { abort }
        \\    raw = trusted_establish_inherited_storage(.address = address, .root = root).raw
        \\}
        \\test_reattach := (.ffi: $&ForeignFunctionInterface, .root: &Any) -> () {
        \\    address ::= _acquire_zeroed_c_heap(.alignment = 8, .size = 8, .ffi = ffi).address
        \\    if address == 0 { return }
        \\    test_forward(.source = address, .root = root)
        \\    trusted_establish_inherited_storage(.address = address, .root = root) -- Already consumed.
        \\}
        \\test_deferred_acquisition := (.ffi: $&ForeignFunctionInterface) -> () {
        \\    address :: UIntNative
        \\    address = _acquire_zeroed_c_heap(.alignment = 8, .size = 8, .ffi = ffi).address
        \\    if address == 0 { return }
        \\    _require_storage_capability(.address = address)
        \\    abort
        \\}
        \\test_pack_acquisition := (.ffi: $&ForeignFunctionInterface) -> (.result: Errable#(AcquiredStorage, (..out_of_memory))) {
        \\    address :: UIntNative
        \\    address = _acquire_zeroed_c_heap(.alignment = 8, .size = 8, .ffi = ffi).address
        \\    if address == 0 { result = ..error(.reason = ..out_of_memory); return }
        \\    local: AcquiredStorage = (._receipt = (.address = address), ._size = 8, ._alignment = 8)
        \\    result = ..ok ~local
        \\}
        \\test_unpack_acquisition := (.ffi: $&ForeignFunctionInterface) -> () {
        \\    pending ::= test_pack_acquisition(.ffi = ffi)
        \\    acquired ::= ~pending
        \\    match acquired {
        \\        ..error _ { return }
        \\        ..ok ~owner {
        \\            moved ::= ~owner
        \\            _require_storage_capability(.address = moved._receipt.address)
        \\            abort
        \\        }
        \\    }
        \\}
        \\test_reuse_transferred_receipt := (.ffi: $&ForeignFunctionInterface) -> () {
        \\    address ::= _acquire_zeroed_c_heap(.alignment = 8, .size = 8, .ffi = ffi).address
        \\    if address == 0 { return }
        \\    owner: AcquiredStorage = (._receipt = (.address = address), ._size = 8, ._alignment = 8)
        \\    _require_storage_capability(.address = owner._receipt.address)
        \\    _require_storage_capability(.address = address) -- The receipt was moved into owner.
        \\    abort
        \\}
        \\test_duplicate_pack := (.ffi: $&ForeignFunctionInterface) -> () {
        \\    address ::= _acquire_zeroed_c_heap(.alignment = 8, .size = 8, .ffi = ffi).address
        \\    if address == 0 { return }
        \\    first: AcquiredStorage = (._receipt = (.address = address), ._size = 8, ._alignment = 8)
        \\    second: AcquiredStorage = (._receipt = (.address = address), ._size = 8, ._alignment = 8) -- Duplicate pack.
        \\    abort
        \\}
        \\test_overwrite_receipt := (.ffi: $&ForeignFunctionInterface) -> () {
        \\    address :: UIntNative
        \\    address = _acquire_zeroed_c_heap(.alignment = 8, .size = 8, .ffi = ffi).address
        \\    if address == 0 { return }
        \\    address = 0
        \\    abort
        \\}
        \\test_failed_acquisition := (.ffi: $&ForeignFunctionInterface) -> () {
        \\    address :: UIntNative
        \\    address = _acquire_zeroed_c_heap(.alignment = 8, .size = 8, .ffi = ffi).address
        \\    if address != 0 { abort }
        \\    _require_storage_capability(.address = address)
        \\}
    });
    defer allocator.free(extended);
    core_file.code = extended;
    defer core_file.code = original;

    _ = try environment.check(.{
        .name = "physical_address_copy",
        .files = &.{.{ .path = "main.rg", .code =
        \\main := () -> () {
        \\    raw ::= raw_pointer#(.t: UInt8)(.address = 42).raw
        \\    copy ::= raw
        \\}
        }},
    });
    _ = try environment.check(.{
        .name = "physical_address_without_backing",
        .files = &.{.{ .path = "main.rg", .code =
        \\main := () -> () {
        \\    ffi ::= ForeignFunctionInterface()
        \\    parent: UInt8 = 0
        \\    test_rebuilt_address(.ffi = $&ffi, .root = erase_reference#(UInt8)(.base = &parent).reference)
        \\}
        }},
        .diagnostic = .{ .origin = .bundled_core, .message = "reference requires live backing storage" },
    });
    inline for (.{ "UIntNative", "String" }) |element| {
        _ = try environment.check(.{
            .name = "typed_heap_cleanup_loop_" ++ element,
            .files = &.{.{ .path = "main.rg", .code = (
                \\main := () -> () {
                \\    ffi ::= ForeignFunctionInterface()
                \\    heap :: CAllocator = (.ffi = $&ffi)
                \\    i :: UIntNative = 0
                \\    while i < 10000 {
                \\        attempt ::= allocate#(.t:
            ) ++ element ++
                \\)(.self = $&heap, .count = 4)
                \\        match attempt {
                \\            ..error _ {}
                \\            ..ok ~owner {}
                \\        }
                \\        i = i + 1
                \\    }
                \\}
            }},
        });
    }
    _ = try environment.check(.{
        .name = "prepare_retired_window",
        .files = &.{.{ .path = "main.rg", .code =
        \\main := () -> () {
        \\    ffi ::= ForeignFunctionInterface()
        \\    test_prepare_retired(.ffi = $&ffi)
        \\}
        }},
        .diagnostic = .{ .origin = .bundled_core, .message = "reference requires live backing storage", .marker = "_prepare_storage_metadata#(.t: String)" },
    });
    _ = try environment.check(.{
        .name = "heap_cleanup_loop",
        .files = &.{.{ .path = "main.rg", .code =
        \\main := () -> () {
        \\    ffi ::= ForeignFunctionInterface()
        \\    heap :: CAllocator = (.ffi = $&ffi)
        \\    i :: UIntNative = 0
        \\    while i < 10000 {
        \\        attempt ::= Allocator#(CAllocator).allocate(.self = $&heap, .size = 32, .alignment = 8)
        \\        match attempt {
        \\            ..error _ {}
        \\            ..ok ~owner {}
        \\        }
        \\        i = i + 1
        \\    }
        \\}
        }},
    });
    _ = try environment.check(.{
        .name = "modified_address_cannot_retire_storage",
        .files = &.{.{ .path = "main.rg", .code =
        \\main := () -> () {
        \\    ffi ::= ForeignFunctionInterface()
        \\    test_modified_address(.ffi = $&ffi)
        \\}
        }},
        .diagnostic = .{ .origin = .bundled_core, .message = "reference requires live backing storage" },
    });

    _ = try environment.check(.{
        .name = "heap_retired_before_cleanup",
        .files = &.{.{ .path = "main.rg", .code =
        \\main := () -> () {
        \\    ffi ::= ForeignFunctionInterface()
        \\    test_early_retirement(.ffi = $&ffi)
        \\}
        }},
        .diagnostic = .{ .origin = .bundled_core, .message = "reference requires live backing storage" },
    });

    _ = try environment.check(.{
        .name = "virtual_heap_cleanup_loop",
        .files = &.{.{ .path = "main.rg", .code =
        \\main := () -> () {
        \\    ffi ::= ForeignFunctionInterface()
        \\    heap :: CAllocator = (.ffi = $&ffi)
        \\    original ::= Virtual#(Allocator)($&heap)
        \\    provider ::= original
        \\    i :: UIntNative = 0
        \\    while i < 10000 {
        \\        attempt ::= provider.allocate(.size = 32, .alignment = 8)
        \\        match attempt {
        \\            ..error _ {}
        \\            ..ok ~owner {}
        \\        }
        \\        i = i + 1
        \\    }
        \\}
        }},
    });
    _ = try environment.check(.{
        .name = "virtual_heap_retired_before_cleanup",
        .files = &.{.{ .path = "main.rg", .code =
        \\main := () -> () {
        \\    ffi ::= ForeignFunctionInterface()
        \\    test_virtual_early_retirement(.ffi = $&ffi)
        \\}
        }},
        .diagnostic = .{ .origin = .bundled_core, .message = "reference requires live backing storage" },
    });

    inline for ([_]bool{ false, true }) |twice| {
        const invocation = if (twice) "true" else "false";
        _ = try environment.check(.{
            .name = if (twice) "export_storage_twice" else "export_storage",
            .files = &.{.{ .path = "main.rg", .code = (
                \\main := () -> () {
                \\    ffi ::= ForeignFunctionInterface()
                \\    parent: UInt8 = 0
                \\    test_export(.ffi = $&ffi, .root = erase_reference#(UInt8)(.base = &parent).reference, .twice =
            ) ++ invocation ++ ")\n}" }},
            .diagnostic = if (twice) .{ .origin = .bundled_core, .message = "reference requires live backing storage" } else null,
        });
    }
    _ = try environment.check(.{
        .name = "retire_region",
        .files = &.{.{ .path = "main.rg", .code =
        \\main := () -> () {
        \\    ffi ::= ForeignFunctionInterface()
        \\    parent: UInt8 = 0
        \\    test_region(.ffi = $&ffi, .root = erase_reference#(UInt8)(.base = &parent).reference, .twice = false)
        \\}
        }},
    });
    _ = try environment.check(.{
        .name = "region_loop",
        .files = &.{.{ .path = "main.rg", .code =
        \\main := () -> () {
        \\    ffi ::= ForeignFunctionInterface()
        \\    parent: UInt8 = 0
        \\    test_region_loop(.ffi = $&ffi, .root = erase_reference#(UInt8)(.base = &parent).reference, .count = 3)
        \\}
        }},
    });
    _ = try environment.check(.{
        .name = "select_retired_region",
        .files = &.{.{ .path = "main.rg", .code =
        \\main := () -> () {
        \\    ffi ::= ForeignFunctionInterface()
        \\    parent: UInt8 = 0
        \\    test_region(.ffi = $&ffi, .root = erase_reference#(UInt8)(.base = &parent).reference, .twice = true)
        \\}
        }},
        .diagnostic = .{ .origin = .bundled_core, .message = "reference requires live backing storage" },
    });
    _ = try environment.check(.{
        .name = "discard_region_custody",
        .files = &.{.{ .path = "main.rg", .code =
        \\main := () -> () {
        \\    ffi ::= ForeignFunctionInterface()
        \\    parent: UInt8 = 0
        \\    test_lost_region(.ffi = $&ffi, .root = erase_reference#(UInt8)(.base = &parent).reference)
        \\}
        }},
        .diagnostic = .{ .origin = .bundled_core, .message = "storage may still have outstanding destruction obligations at this boundary" },
    });
    _ = try environment.check(.{
        .name = "attach",
        .files = &.{.{ .path = "main.rg", .code =
        \\main := () -> () {
        \\    ffi ::= ForeignFunctionInterface()
        \\    parent: UInt8 = 0
        \\    test_attach(.ffi = $&ffi, .root = erase_reference#(UInt8)(.base = &parent).reference)
        \\}
        }},
    });
    _ = try environment.check(.{
        .name = "alias",
        .files = &.{.{ .path = "main.rg", .code =
        \\main := () -> () {
        \\    ffi ::= ForeignFunctionInterface()
        \\    parent: UInt8 = 0
        \\    test_alias(.ffi = $&ffi, .root = erase_reference#(UInt8)(.base = &parent).reference)
        \\}
        }},
        .diagnostic = .{ .origin = .bundled_core, .message = "cannot bind one receipt to multiple linear inputs" },
    });
    _ = try environment.check(.{
        .name = "retain",
        .files = &.{.{ .path = "main.rg", .code =
        \\main := () -> () {
        \\    ffi ::= ForeignFunctionInterface()
        \\    parent: UInt8 = 0
        \\    result ::= test_inherit(.ffi = $&ffi, .root = erase_reference#(UInt8)(.base = &parent).reference)
        \\}
        }},
    });
    _ = try environment.check(.{
        .name = "escape_inherited_address",
        .files = &.{.{ .path = "main.rg", .code =
        \\forward_address := (.input: RawPointer#(UInt8)) -> (.raw: RawPointer#(UInt8)) {
        \\    raw = input
        \\}
        \\escape := (.ffi: $&ForeignFunctionInterface) -> (.raw: RawPointer#(UInt8)) {
        \\    parent: UInt8 = 0
        \\    borrowed ::= test_inherit(.ffi = ffi, .root = erase_reference#(UInt8)(.base = &parent).reference).raw
        \\    raw = forward_address(.input = borrowed).raw
        \\}
        \\main := () -> () {
        \\    ffi ::= ForeignFunctionInterface()
        \\    result ::= escape(.ffi = $&ffi)
        \\}
        }},
        .diagnostic = .{ .message = "observation depends on storage that cannot escape this function" },
    });
    _ = try environment.check(.{
        .name = "attach_expired_parent",
        .files = &.{.{ .path = "main.rg", .code =
        \\main := () -> () {
        \\    ffi ::= ForeignFunctionInterface()
        \\    parent :: UInt8 = 0
        \\    destination :: UInt8
        \\    old := &parent
        \\    relocate(.source = $&parent, .destination = $&destination)
        \\    test_attach(.ffi = $&ffi, .root = erase_reference#(UInt8)(.base = old).reference)
        \\}
        }},
        .diagnostic = .{ .origin = .bundled_core, .message = "reference observes an expired storage generation" },
    });
    _ = try environment.check(.{
        .name = "reattach",
        .files = &.{.{ .path = "main.rg", .code =
        \\main := () -> () {
        \\    ffi ::= ForeignFunctionInterface()
        \\    parent: UInt8 = 0
        \\    test_reattach(.ffi = $&ffi, .root = erase_reference#(UInt8)(.base = &parent).reference)
        \\}
        }},
        .diagnostic = .{ .origin = .bundled_core, .message = "operation requires an available storage acquisition receipt", .marker = "trusted_establish_inherited_storage(.address = address, .root = root) -- Already consumed." },
    });
    _ = try environment.check(.{
        .name = "deferred_native_acquisition",
        .files = &.{.{ .path = "main.rg", .code =
        \\main := () -> () {
        \\    ffi ::= ForeignFunctionInterface()
        \\    test_deferred_acquisition(.ffi = $&ffi)
        \\}
        }},
    });
    _ = try environment.check(.{
        .name = "publish_acquisition_receipt",
        .files = &.{.{ .path = "main.rg", .code =
        \\main := () -> () {
        \\    ffi ::= ForeignFunctionInterface()
        \\    test_unpack_acquisition(.ffi = $&ffi)
        \\}
        }},
    });
    _ = try environment.check(.{
        .name = "failed_deferred_native_acquisition",
        .files = &.{.{ .path = "main.rg", .code =
        \\main := () -> () {
        \\    ffi ::= ForeignFunctionInterface()
        \\    test_failed_acquisition(.ffi = $&ffi)
        \\}
        }},
        .diagnostic = .{ .origin = .bundled_core, .message = "operation requires an available storage acquisition receipt" },
    });
    _ = try environment.check(.{
        .name = "reuse_transferred_receipt",
        .files = &.{.{ .path = "main.rg", .code =
        \\main := () -> () {
        \\    ffi ::= ForeignFunctionInterface()
        \\    test_reuse_transferred_receipt(.ffi = $&ffi)
        \\}
        }},
        .diagnostic = .{ .origin = .bundled_core, .message = "operation requires an available storage acquisition receipt", .marker = "_require_storage_capability(.address = address) -- The receipt was moved into owner." },
    });
    _ = try environment.check(.{
        .name = "duplicate_pack",
        .files = &.{.{ .path = "main.rg", .code =
        \\main := () -> () {
        \\    ffi ::= ForeignFunctionInterface()
        \\    test_duplicate_pack(.ffi = $&ffi)
        \\}
        }},
        .diagnostic = .{ .origin = .bundled_core, .message = "operation requires an available storage acquisition receipt", .marker = "address), ._size = 8, ._alignment = 8) -- Duplicate pack." },
    });
    _ = try environment.check(.{
        .name = "overwrite_live_receipt",
        .files = &.{.{ .path = "main.rg", .code =
        \\main := () -> () {
        \\    ffi ::= ForeignFunctionInterface()
        \\    test_overwrite_receipt(.ffi = $&ffi)
        \\}
        }},
        .diagnostic = .{ .origin = .bundled_core, .message = "cannot overwrite an outstanding receipt" },
    });
}

test "compositional safety executes explicit byte extent checks" {
    const allocator = std.testing.allocator;
    var environment = try Environment.init(allocator, std.testing.io);
    defer environment.deinit();
    const core_file = for (environment.core.items) |*file| {
        if (std.mem.endsWith(u8, file.path, "/heap_allocation/RawPointer.rg")) break file;
    } else return error.MissingCoreRawPointer;
    const original = core_file.code;
    const extended = try std.mem.concat(allocator, u8, &.{
        original, "\n",
        \\test_byte_subrange := (.address: UIntNative, .size: UIntNative) -> () {
        \\    _require_byte_subrange(.base = 16, .extent = 8, .address = address, .size = size)
        \\}
    });
    defer allocator.free(extended);
    core_file.code = extended;
    defer core_file.code = original;

    try std.testing.expectEqual(@as(i128, 42), try environment.execute(.{
        .name = "empty_byte_subrange_at_end",
        .files = &.{.{ .path = "main.rg", .code =
        \\main := () -> (.status_code: Int32) {
        \\    test_byte_subrange(.address = 24, .size = 0)
        \\    status_code = 42
        \\}
        }},
    }, .{}));
    try std.testing.expectError(error.ExecutionAborted, environment.execute(.{
        .name = "byte_subrange_past_end",
        .files = &.{.{ .path = "main.rg", .code =
        \\main := () -> (.status_code: Int32) {
        \\    test_byte_subrange(.address = 24, .size = 1)
        \\    status_code = 42
        \\}
        }},
    }, .{}));
}

test "compositional safety checks logical positions independently of byte addresses" {
    const a = std.testing.allocator;
    var environment = try Environment.init(a, std.testing.io);
    defer environment.deinit();
    const file = for (environment.core.items) |*candidate| {
        if (std.mem.endsWith(u8, candidate.path, "/memory/MaybeUninit.rg")) break candidate;
    } else return error.MissingCoreMaybeUninit;
    const original = file.code;
    const extended = try std.mem.concat(a, u8, &.{
        original, "\n",
        \\TestEmpty: Type = ()
        \\test_position := (.index: UIntNative, .count: UIntNative) -> (.address: UIntNative) {
        \\    raw ::= raw_pointer#(.t: UInt8)(.address = 16).raw
        \\    window: _StorageWindow = (
        \\        .base = raw, .extent = 0, .alignment = 1, .start = 16, .length = 0,
        \\        .token = 0, .stride = 0, .count = count
        \\    )
        \\    _require_window_index#(.t: TestEmpty)(.window = &window, .index = index)
        \\    slot: MaybeUninit#(TestEmpty) = (
        \\        ._raw = raw_pointer#(.t: TestEmpty)(.address = window.start).raw, ._index = index
        \\    )
        \\    address = uninit_slot_address(.slot = slot).address
        \\}
    });
    defer a.free(extended);
    file.code = extended;
    defer file.code = original;

    for ([_][2]usize{ .{ 0, 2 }, .{ 1, 2 }, .{ 2, 2 }, .{ 0, 0 } }) |pair| {
        const source = try std.fmt.allocPrint(a,
            \\main := () -> (.status_code: Int32) {{
            \\    address ::= test_position(.index = {d}, .count = {d}).address
            \\    if address == 16 {{ status_code = 42 }} else {{ status_code = 0 }}
            \\}}
        , .{ pair[0], pair[1] });
        defer a.free(source);
        const result = environment.execute(.{
            .name = "zero_sized_window_selection",
            .files = &.{.{ .path = "main.rg", .code = source }},
        }, .{});
        if (pair[0] < pair[1]) {
            try std.testing.expectEqual(@as(i128, 42), try result);
        } else try std.testing.expectError(error.ExecutionAborted, result);
    }
}

test "safety relocation rejects overlapping union fields" {
    const allocator = std.testing.allocator;
    var environment = try Environment.init(allocator, std.testing.io);
    defer environment.deinit();
    _ = try environment.check(.{
        .name = "relocation_union_overlap",
        .files = &.{.{ .path = "main.rg", .code =
        \\Number: CUnion = (.first: Int32, .second: Int32)
        \\main := () -> () {
        \\    number: Number = (.first = 1)
        \\    relocate(.source = $&number.first, .destination = $&number.second)
        \\}
        }},
        .diagnostic = .{ .message = "relocation requires distinct, non-overlapping source and destination storage" },
    });
}

test "compositional call arguments remain observable before divergence" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\ignore := (.x: Int32) -> () {}
        \\wrapper := (.value: &Int32) -> () {
        \\    ignore(value&)
    ;
    const caller =
        \\}
        \\main := () -> () {
        \\    value :: Int32
    ;
    const use = "\n    wrapper(&value)\n}";
    inline for (.{ "while true { continue }", "abort", "return" }, 0..) |ending, index| {
        const code = prefix ++ "\n    " ++ ending ++ "\n" ++ caller;
        _ = try environment.check(.{
            .name = std.fmt.comptimePrint("ignored_empty_{d}", .{index}),
            .files = &.{.{ .path = "main.rg", .code = code ++ use }},
            .diagnostic = .{ .message = "cannot read an uninitialized value" },
        });
        _ = try environment.check(.{
            .name = std.fmt.comptimePrint("ignored_full_{d}", .{index}),
            .files = &.{.{ .path = "main.rg", .code = code ++ " = 42" ++ use }},
        });
    }
    inline for (.{ "while true { continue }", "abort" }, 0..) |ending, index| {
        const code = "halt := (.x: Int32) -> () { " ++ ending ++ " }\n" ++
            "wrapper := (.value: &Int32) -> () { halt(value&)\n" ++ caller;
        _ = try environment.check(.{
            .name = std.fmt.comptimePrint("halt_empty_{d}", .{index}),
            .files = &.{.{ .path = "main.rg", .code = code ++ use }},
            .diagnostic = .{ .message = "cannot read an uninitialized value" },
        });
        _ = try environment.check(.{
            .name = std.fmt.comptimePrint("halt_full_{d}", .{index}),
            .files = &.{.{ .path = "main.rg", .code = code ++ " = 42" ++ use }},
        });
    }
}

test "sparse compositional graph publishes a runtime loop with repeated custody transfer" {
    const allocator = std.testing.allocator;
    var environment = try Environment.init(allocator, std.testing.io);
    defer environment.deinit();
    _ = try environment.check(.{
        .name = "conditional_relocation_loop",
        .files = &.{.{ .path = "main.rg", .code =
        \\transfer := (.source: $&Int32, .destination: $&Int32, .flag: Bool, .expected: Bool) -> () {
        \\    run_once ::= true
        \\    while run_once { run_once = false }
        \\    skip := false
        \\    if skip { unused := 4 }
        \\    enabled := flag
        \\    if enabled == expected {} else {
        \\        while true {
        \\            relocate(source, destination)
        \\            relocate(destination, source)
        \\            continue
        \\        }
        \\    }
        \\}
        \\forward := (.source: $&Int32, .destination: $&Int32, .flag: Bool) -> () {
        \\    alias := source
        \\    enabled ::= false
        \\    enabled = flag
        \\    transfer(.flag = enabled, .destination = destination, .source = alias, .expected = false)
        \\}
        \\transfer_once := (.source: $&Int32, .destination: $&Int32) -> () {
        \\    relocate(source, destination)
        \\}
        \\transfer_copy := (.source: $&Int32, .destination: $&Int32) -> () {
        \\    selected := destination
        \\    transfer_once(source, selected)
        \\}
        \\Destination := (.slot: $&Int32)
        \\transfer_projected := (.source: $&Int32, .destination: Destination) -> () {
        \\    relocate(source, destination.slot)
        \\}
        \\forward_projected := (.source: $&Int32, .destination: $&Int32) -> () {
        \\    transfer_projected(source, (.slot = destination))
        \\}
        \\fixed := (.source: $&Int32, .destination: $&Int32) -> () {
        \\    disabled := false
        \\    forward(source, destination, disabled)
        \\}
        \\main := () -> () {
        \\    source :: Int32 = 1
        \\    destination :: Int32
        \\    fixed($&source, $&destination)
        \\    other :: Int32 = 2
        \\    vacant :: Int32
        \\    transfer_copy($&other, $&vacant)
        \\    projected_source :: Int32 = 3
        \\    projected_vacant :: Int32
        \\    forward_projected($&projected_source, $&projected_vacant)
        \\}
        }},
        .check_graph = struct {
            fn check(graph: *const @import("global/graph.zig").GlobalSemanticGraph) !void {
                const Effect = @import("safety/effect_summary.zig").EffectSummary;
                var publisher = FunctionEffects.Publisher.init(allocator, graph);
                defer publisher.deinit();
                const function = for (graph.functions.items, 0..) |item, index| {
                    if (item.body != null and std.mem.eql(u8, graph.text(graph.declarationSourceName(item.declaration)), "forward"))
                        break @as(@import("global/graph.zig").GlobalFunctionId, @enumFromInt(index));
                } else return error.MissingRelocation;
                const publication = try publisher.inferFlow(function);
                try std.testing.expectEqual(publication, try publisher.inferFlow(function));
                var functions = publisher.flows.keyIterator();
                var primitives: usize = 0;
                while (functions.next()) |id| {
                    if (graph.function(id.*).safety_primitive == .relocate) primitives += 1;
                }
                try std.testing.expectEqual(@as(usize, 1), primitives);
                try std.testing.expectEqual(@as(usize, 3), publisher.flows.count());
                const fixed = for (graph.functions.items, 0..) |item, index| {
                    if (item.body != null and std.mem.eql(u8, graph.text(graph.declarationSourceName(item.declaration)), "fixed"))
                        break @as(@import("global/graph.zig").GlobalFunctionId, @enumFromInt(index));
                } else return error.MissingRelocation;
                const specialized = try publisher.inferFlow(fixed);
                try std.testing.expectEqual(@as(usize, 14), specialized.inputs.len);
                try std.testing.expectEqual(@as(usize, 1), specialized.effects.effects.items.len);
                try std.testing.expectEqual(@as(usize, 0), specialized.diagnostic_sites.len);
                try std.testing.expect(specialized.effects.effects.items[0].identity);
                var live_sites = try std.DynamicBitSetUnmanaged.initEmpty(allocator, publication.diagnostic_sites.len);
                defer live_sites.deinit(allocator);
                for (publication.effects.effects.items) |effect| for (effect.checks.items) |obligation| {
                    if (obligation.origin) |origin| live_sites.set(@intFromEnum(origin));
                };
                try std.testing.expectEqual(publication.diagnostic_sites.len, live_sites.count());

                {
                    const transfer_copy = for (graph.functions.items, 0..) |item, index| {
                        if (item.body != null and std.mem.eql(u8, graph.text(graph.declarationSourceName(item.declaration)), "transfer_copy"))
                            break @as(@import("global/graph.zig").GlobalFunctionId, @enumFromInt(index));
                    } else return error.MissingRelocation;
                    const transferred = try publisher.inferFlow(transfer_copy);
                    const generation: Effect.Value = .{ .generation = .{ .invocation = 0, .name = 0 } };
                    const available: Effect.Value = .{ .boolean = true };
                    const unavailable: Effect.Value = .{ .boolean = false };
                    const stale: Effect.Value = .{ .generation = .{ .invocation = 0, .name = 1 } };
                    const inputs = [_]Effect.Value{
                        available,   available, generation, .{ .custody = 0 },
                        unavailable, available, generation, .{ .custody = null },
                        generation,  available, available,  stale,
                        available,   available,
                    };
                    var returned = false;
                    for (transferred.effects.effects.items) |*effect| {
                        var output: [inputs.len]Effect.Value = undefined;
                        switch (try effect.executeChecked(allocator, &.{ 0, 0, 0, 0, 1, 1, 1, 1, 0, 0, 0, 1, 1, 1 }, &inputs, &output, 1)) {
                            .disabled => {},
                            .failure => return error.UnexpectedDiagnostic,
                            .normal => {
                                try std.testing.expect(!output[0].boolean and output[4].boolean);
                                try std.testing.expectEqual(@as(u64, 1), output[2].generation.invocation);
                                try std.testing.expectEqualDeep(stale, output[11]);
                                returned = true;
                            },
                        }
                    }
                    try std.testing.expect(returned);
                }

                {
                    const projected = for (graph.functions.items, 0..) |item, index| {
                        if (item.body != null and std.mem.eql(u8, graph.text(graph.declarationSourceName(item.declaration)), "forward_projected"))
                            break @as(@import("global/graph.zig").GlobalFunctionId, @enumFromInt(index));
                    } else return error.MissingRelocation;
                    const effects = try publisher.inferFlow(projected);
                    try std.testing.expectEqual(@as(usize, 14), effects.inputs.len);
                    const generation: Effect.Value = .{ .generation = .{ .invocation = 0, .name = 1 } };
                    const old: Effect.Value = .{ .generation = .{ .invocation = 0, .name = 2 } };
                    var input_values: [14]Effect.Value = undefined;
                    var regions: [14]u32 = undefined;
                    for (effects.inputs, &input_values, &regions) |port, *slot, *region| {
                        region.* = port.property.region;
                        slot.* = switch (port.property.kind) {
                            .custody => .{ .custody = if (region.* == 0) 7 else null },
                            .generation => generation,
                            .generation_snapshot => if (region.* == 0) generation else old,
                            .occupancy => .{ .boolean = region.* == 0 },
                            else => .{ .boolean = true },
                        };
                    }
                    var reached = false;
                    for (effects.effects.effects.items) |*effect| {
                        var output: [14]Effect.Value = undefined;
                        switch (try effect.executeChecked(allocator, &regions, &input_values, &output, 1)) {
                            .disabled => {},
                            .failure => return error.UnexpectedDiagnostic,
                            .normal => {
                                for (effects.inputs, output) |port, value| {
                                    if (port.property.kind == .custody)
                                        try std.testing.expectEqual(@as(?u128, if (port.property.region == 0) null else 7), value.custody);
                                    if (port.property.region != 0 and port.property.kind == .generation_snapshot)
                                        try std.testing.expectEqualDeep(old, value);
                                }
                                reached = true;
                            },
                        }
                    }
                    try std.testing.expect(reached);
                }

                const signature = graph.function(function);
                const formals = graph.binding_refs.items[signature.input_bindings.start..][0..signature.input_bindings.len];
                try std.testing.expectEqual(@as(usize, 15), publication.inputs.len);
                var binding_map: [15]u32 = undefined;
                for (publication.inputs, &binding_map) |port, *slot| {
                    const ordinal = std.mem.indexOfScalar(@TypeOf(port.binding), formals, port.binding) orelse
                        return error.UnboundEffectInput;
                    slot.* = @intCast(ordinal);
                    try std.testing.expectEqual(ordinal == 2, port.property.kind == .control);
                }
                for ([_]bool{ false, true }) |flag| {
                    const generation: Effect.Value = .{ .generation = .{ .invocation = 0, .name = 0 } };
                    const entry = [_]Effect.Value{
                        .{ .boolean = true },  .{ .boolean = true }, generation,           .{ .custody = 0 },
                        .{ .boolean = false }, .{ .boolean = true }, generation,           .{ .custody = null },
                        .{ .boolean = flag },  generation,           .{ .boolean = true }, .{ .boolean = true },
                        generation,            .{ .boolean = true }, .{ .boolean = true },
                    };
                    var normal: usize = 0;
                    for (publication.effects.effects.items) |*effect| {
                        var output: [entry.len]Effect.Value = undefined;
                        switch (try effect.executeChecked(allocator, &binding_map, &entry, &output, 1)) {
                            .disabled => {},
                            .failure => return error.UnexpectedDiagnostic,
                            .normal => {
                                normal += 1;
                                try std.testing.expect(output[0].boolean);
                                try std.testing.expect(!output[4].boolean);
                                try std.testing.expectEqual(@as(?u128, 0), output[3].custody);
                            },
                        }
                    }
                    try std.testing.expectEqual(@as(usize, @intFromBool(!flag)), normal);

                    var aliased = entry;
                    aliased[4..8].* = entry[0..4].*;
                    var separation_failed = false;
                    for (publication.effects.effects.items) |*effect| {
                        var output: [entry.len]Effect.Value = undefined;
                        const outcome = try effect.executeChecked(allocator, &([_]u32{0} ** entry.len), &aliased, &output, 1);
                        if (outcome == .failure) {
                            const site = publication.diagnostic_sites[@intFromEnum(outcome.failure)];
                            try std.testing.expectEqual(FunctionEffects.DiagnosticSite.separation_step, site.step);
                            try std.testing.expect(site.call != null);
                            separation_failed = true;
                        }
                    }
                    try std.testing.expectEqual(flag, separation_failed);

                    var stale = entry;
                    stale[9] = .{ .generation = .{ .invocation = 0, .name = 1 } };
                    var stale_source_failed = false;
                    for (publication.effects.effects.items) |*effect| {
                        var output: [entry.len]Effect.Value = undefined;
                        const outcome = try effect.executeChecked(allocator, &binding_map, &stale, &output, 1);
                        if (outcome == .failure) {
                            const site = publication.diagnostic_sites[@intFromEnum(outcome.failure)];
                            try std.testing.expectEqual(@import("safety/relocation_semantics.zig").source_generation_step, site.step);
                            stale_source_failed = true;
                        }
                    }
                    try std.testing.expectEqual(flag, stale_source_failed);

                    var ended_backing = entry;
                    ended_backing[14] = .{ .boolean = false };
                    var backing_failed = false;
                    for (publication.effects.effects.items) |*effect| {
                        var output: [entry.len]Effect.Value = undefined;
                        const outcome = try effect.executeChecked(allocator, &binding_map, &ended_backing, &output, 1);
                        if (outcome == .failure) {
                            const site = publication.diagnostic_sites[@intFromEnum(outcome.failure)];
                            try std.testing.expectEqual(@import("safety/relocation_semantics.zig").destination_backing_step, site.step);
                            backing_failed = true;
                        }
                    }
                    try std.testing.expectEqual(flag, backing_failed);
                }
            }
        }.check,
    });
}

test "sparse compositional graph publishes a boolean result from ordinary assignments" {
    const allocator = std.testing.allocator;
    var environment = try Environment.init(allocator, std.testing.io);
    defer environment.deinit();
    _ = try environment.check(.{
        .name = "boolean_effect_result",
        .files = &.{.{ .path = "main.rg", .code =
        \\choose := (.flag: Bool) -> (.answer: Bool) {
        \\    if flag { answer = false } else { answer = true }
        \\}
        \\relay := (.flag: Bool) -> (.answer: Bool) {
        \\    intermediate := choose(flag)
        \\    answer = choose(intermediate)
        \\}
        \\main := () -> () {
        \\    value := relay(true)
        \\    if value {} else { abort }
        \\}
        }},
        .check_graph = struct {
            fn check(graph: *const @import("global/graph.zig").GlobalSemanticGraph) !void {
                var publisher = FunctionEffects.Publisher.init(allocator, graph);
                defer publisher.deinit();
                const function = for (graph.functions.items, 0..) |item, index| {
                    if (item.body != null and std.mem.eql(u8, graph.text(graph.declarationSourceName(item.declaration)), "choose"))
                        break @as(@import("global/graph.zig").GlobalFunctionId, @enumFromInt(index));
                } else return error.MissingEffectFunction;
                const publication = try publisher.inferFlow(function);
                try std.testing.expectEqual(@as(usize, 1), publication.inputs.len);
                try std.testing.expectEqual(@as(usize, 1), publication.results.len);
                const relay = for (graph.functions.items, 0..) |item, index| {
                    if (item.body != null and std.mem.eql(u8, graph.text(graph.declarationSourceName(item.declaration)), "relay"))
                        break @as(@import("global/graph.zig").GlobalFunctionId, @enumFromInt(index));
                } else return error.MissingEffectFunction;
                const composed = try publisher.inferFlow(relay);
                const main = for (graph.functions.items, 0..) |item, index| {
                    if (item.body != null and std.mem.eql(u8, graph.text(graph.declarationSourceName(item.declaration)), "main"))
                        break @as(@import("global/graph.zig").GlobalFunctionId, @enumFromInt(index));
                } else return error.MissingEffectFunction;
                const caller = try publisher.inferFlow(main);
                try std.testing.expectEqual(@as(usize, 1), caller.effects.effects.items.len);
                try std.testing.expect(caller.effects.effects.items[0].identity);
                for ([_]bool{ false, true }) |flag| {
                    var normal: usize = 0;
                    for (publication.effects.effects.items) |*effect| {
                        var output: [2]bool = undefined;
                        switch (effect.execute(&.{ 0, 1 }, &[_]bool{ flag, false }, &output, 0)) {
                            .disabled => {},
                            .failure => return error.UnexpectedDiagnostic,
                            .normal => {
                                normal += 1;
                                try std.testing.expectEqual(!flag, output[1]);
                            },
                        }
                    }
                    try std.testing.expectEqual(@as(usize, 1), normal);
                    var relay_returns: usize = 0;
                    for (composed.effects.effects.items) |*effect| {
                        var output: [2]bool = undefined;
                        switch (effect.execute(&.{ 0, 1 }, &[_]bool{ flag, false }, &output, 0)) {
                            .disabled => {},
                            .failure => return error.UnexpectedDiagnostic,
                            .normal => {
                                relay_returns += 1;
                                try std.testing.expectEqual(flag, output[1]);
                            },
                        }
                    }
                    try std.testing.expectEqual(@as(usize, 1), relay_returns);
                }
            }
        }.check,
    });
}

test "sparse compositional graph publishes initialized record results without their values" {
    const allocator = std.testing.allocator;
    var environment = try Environment.init(allocator, std.testing.io);
    defer environment.deinit();
    _ = try environment.check(.{
        .name = "record_effect_result",
        .files = &.{.{ .path = "main.rg", .code =
        \\Payload := (.count: Int32, .values: [2]Int32)
        \\Record := (.payload: Payload, .flag: Bool)
        \\produce := (.initial: Int32) -> (.result: Record) {
        \\    result = (.payload = (.count = initial, .values = (initial, 42)), .flag = true)
        \\}
        \\forward := (.initial: Int32) -> (.result: Int32) {
        \\    result = initial
        \\}
        \\relay := () -> (.result: Int32) {
        \\    record := produce(42)
        \\    result = forward(record.payload.count)
        \\}
        \\main := () -> (.status_code: Int32) {
        \\    status_code = relay()
        \\}
        }},
        .check_graph = struct {
            fn check(graph: *const @import("global/graph.zig").GlobalSemanticGraph) !void {
                var publisher = FunctionEffects.Publisher.init(allocator, graph);
                defer publisher.deinit();
                const function = for (graph.functions.items, 0..) |item, index| {
                    if (item.body != null and std.mem.eql(u8, graph.text(graph.declarationSourceName(item.declaration)), "main"))
                        break @as(@import("global/graph.zig").GlobalFunctionId, @enumFromInt(index));
                } else return error.MissingEffectFunction;
                const publication = try publisher.inferFlow(function);
                try std.testing.expectEqual(@as(usize, 0), publication.inputs.len);
                try std.testing.expectEqual(@as(usize, 1), publication.results.len);
                try std.testing.expectEqual(@as(usize, 1), publication.effects.effects.items.len);
                var output: [1]bool = undefined;
                const effect = &publication.effects.effects.items[0];
                try std.testing.expectEqual(.normal, effect.execute(&.{0}, &[_]bool{false}, &output, 0));
                try std.testing.expect(output[0]);
            }
        }.check,
    });
}

test "sparse compositional graph closes numeric loops using initialization only" {
    const allocator = std.testing.allocator;
    var environment = try Environment.init(allocator, std.testing.io);
    defer environment.deinit();
    _ = try environment.check(.{
        .name = "numeric_loop_effect",
        .files = &.{.{ .path = "main.rg", .code =
        \\count := (.limit: Int32) -> (.result: Int32) {
        \\    index :: Int32 = 0
        \\    while index < limit { index = index + 1 }
        \\    result = index
        \\}
        \\main := () -> (.status_code: Int32) {
        \\    status_code = count(42)
        \\}
        }},
        .check_graph = struct {
            fn check(graph: *const @import("global/graph.zig").GlobalSemanticGraph) !void {
                var publisher = FunctionEffects.Publisher.init(allocator, graph);
                defer publisher.deinit();
                const function = for (graph.functions.items, 0..) |item, index| {
                    if (item.body != null and std.mem.eql(u8, graph.text(graph.declarationSourceName(item.declaration)), "main"))
                        break @as(@import("global/graph.zig").GlobalFunctionId, @enumFromInt(index));
                } else return error.MissingEffectFunction;
                const publication = try publisher.inferFlow(function);
                try std.testing.expectEqual(@as(usize, 1), publication.effects.effects.items.len);
                const effect = &publication.effects.effects.items[0];
                var output: [1]bool = undefined;
                try std.testing.expectEqual(.normal, effect.execute(&.{0}, &[_]bool{false}, &output, 0));
                try std.testing.expect(output[0]);
            }
        }.check,
    });
}

test "production compositional safety guards the destructor of an optional nested owner" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\Item := (.counter: $&Int32)
        \\implement Deinit#(Item) (.deinit = (.self: $&Item) -> () {
        \\    self&.counter& = self&.counter& + 1
        \\})
        \\Child := (.item: Item)
        \\Maybe: Type = (..empty, ..some(.value: Child))
        \\forward := (.input: Maybe) -> (.result: Maybe) { result = ~input }
        \\main := () -> (.status_code: Int32) {
        \\    count :: Int32 = 0
        \\    if true {
    ;
    const present = prefix ++ "\n" ++ (
        \\        child: Child = (.item = (.counter = $&count))
        \\        value: Maybe = ..some(.value = ~child)
    );
    const empty = prefix ++ "\n        value: Maybe = ..empty";
    const move = "\n        returned ::= forward(~value)\n";
    const finish = "    }\n    status_code = count\n}";
    inline for (.{ present, empty }, .{ 1, 0 }, .{ "present", "empty" }) |source, expected, name| {
        try std.testing.expectEqual(@as(i128, expected), try environment.execute(.{
            .name = "optional_cleanup_" ++ name,
            .files = &.{.{ .path = "main.rg", .code = source ++ move ++ finish }},
        }, .{}));
    }
    const extract = "        match returned { ..empty { abort } ..some ~payload {} }\n";
    try std.testing.expectEqual(@as(i128, 1), try environment.execute(.{
        .name = "optional_cleanup_extracted",
        .files = &.{.{ .path = "main.rg", .code = present ++ move ++ extract ++ finish }},
    }, .{}));
    const destroy = "        match returned { ..empty { abort } ..some ~payload { deinit(.self = $&payload.value.item) } }\n";
    try std.testing.expectEqual(@as(i128, 1), try environment.execute(.{
        .name = "optional_cleanup_explicit",
        .files = &.{.{ .path = "main.rg", .code = present ++ move ++ destroy ++ finish }},
    }, .{}));
    const expire = "        other :: Int32\n        relocate($&count, $&other)\n    }\n    status_code = 0\n}";
    _ = try environment.check(.{
        .name = "optional_cleanup_expired",
        .files = &.{.{ .path = "main.rg", .code = present ++ move ++ expire }},
        .diagnostic = .{ .message = "reference observes an expired storage generation" },
    });
}

test "sparse compositional graph transfers and cleans up an optional nested owner" {
    const allocator = std.testing.allocator;
    var environment = try Environment.init(allocator, std.testing.io);
    defer environment.deinit();
    _ = try environment.check(.{
        .name = "optional_nested_owner",
        .files = &.{.{ .path = "main.rg", .code =
        \\Borrow := (.reference: &Int32)
        \\Owned := (.value: Int32, .borrow: Borrow)
        \\implement Deinit#(Owned) (
        \\    .deinit = (.self: $&Owned) -> () {}
        \\)
        \\NestedOwner := (.inner: Owned)
        \\return_nested_owner := (.source: NestedOwner) -> (.result: NestedOwner) {
        \\    result = ~source
        \\}
        \\MaybeNestedOwner: Type = (..empty, ..some(.value: NestedOwner))
        \\return_maybe_owner := (.source: MaybeNestedOwner) -> (.result: MaybeNestedOwner) {
        \\    result = ~source
        \\}
        \\main := () -> (.status_code: Int32) {
        \\    source :: Int32 = 42
        \\    inner: Owned = (.value = 8, .borrow = (.reference = &source))
        \\    nested: NestedOwner = (.inner = ~inner)
        \\    nested_result := return_nested_owner(~nested)
        \\    status_code = nested_result.inner.borrow.reference&
        \\    optional_owner: MaybeNestedOwner = ..some(.value = ~nested_result)
        \\    forwarded_owner := return_maybe_owner(~optional_owner)
        \\}
        }},
        .check_graph = struct {
            fn check(graph: *const @import("global/graph.zig").GlobalSemanticGraph) !void {
                var publisher = FunctionEffects.Publisher.init(allocator, graph);
                defer publisher.deinit();
                const function = for (graph.functions.items, 0..) |item, index| {
                    if (item.body != null and std.mem.eql(u8, graph.text(graph.declarationSourceName(item.declaration)), "return_maybe_owner"))
                        break @as(@import("global/graph.zig").GlobalFunctionId, @enumFromInt(index));
                } else return error.MissingEffectFunction;
                const publication = try publisher.inferFlow(function);
                try std.testing.expect(publication.provesExactMovedInput(publication.inputs[0].binding));
            }
        }.check,
    });
}

test "sparse compositional graph preserves reference read obligations across calls" {
    const allocator = std.testing.allocator;
    var environment = try Environment.init(allocator, std.testing.io);
    defer environment.deinit();
    _ = try environment.check(.{
        .name = "reference_read_effect",
        .files = &.{.{ .path = "main.rg", .code =
        \\read := (.source: &Int32) -> (.result: Int32) {
        \\    result = source&
        \\}
        \\forward := (.source: &Int32) -> (.result: Int32) {
        \\    result = read(source)
        \\}
        \\store := (.destination: $&Int32, .value: Int32) -> () {
        \\    destination&= value
        \\}
        \\update := (.destination: $&Int32, .source: &Int32) -> (.result: Int32) {
        \\    store(destination, 42)
        \\    result = source&
        \\}
        \\element := (.source: &[2]Int32, .index: UIntNative) -> (.result: Int32) {
        \\    result = source&[index]
        \\}
        \\forward_element := (.source: &[2]Int32, .index: UIntNative) -> (.result: Int32) {
        \\    result = element(source, index)
        \\}
        \\Borrow := (.reference: &Int32)
        \\Envelope := (.nested: Borrow)
        \\read_nested := (.input: Envelope) -> (.result: Int32) {
        \\    result = input.nested.reference&
        \\}
        \\forward_field := (.input: Envelope) -> (.result: Int32) {
        \\    result = read(input.nested.reference)
        \\}
        \\forward_nested := (.input: Envelope) -> (.result: Int32) {
        \\    result = read_nested(.input = (.nested = (.reference = input.nested.reference)))
        \\}
        \\borrow_nested := (.input: Envelope) -> (.result: &Int32) {
        \\    result = input.nested.reference
        \\}
        \\readonly_ref := (.source: $&Int32) -> (.result: &Int32) {
        \\    copied := read_reference#(.t: Int32)(.base = source).reference
        \\    result = copied
        \\}
        \\forward_readonly_copy := (.source: $&Int32) -> (.result: Int32) {
        \\    copied := read_reference#(.t: Int32)(.base = source).reference
        \\    result = read(copied)
        \\}
        \\observe_and_return := (.source: &Int32) -> (.result: &Int32) {
        \\    observed := source&
        \\    result = source
        \\}
        \\discard_reference := (.source: &Int32) -> () {
        \\    observe_and_return(source)
        \\}
        \\select_ref := (.left: &Int32, .right: &Int32, .flag: Bool) -> (.result: &Int32) {
        \\    if flag { result = left } else { result = right }
        \\}
        \\relay_ref := (.left: &Int32, .right: &Int32, .flag: Bool) -> (.result: &Int32) {
        \\    selected := select_ref(left, right, flag)
        \\    result = selected
        \\}
        \\relay_left := (.left: &Int32, .right: &Int32) -> (.result: &Int32) {
        \\    result = select_ref(left, right, true)
        \\}
        \\select_envelope := (.left: &Int32, .right: &Int32, .flag: Bool) -> (.result: Envelope) {
        \\    if flag {
        \\        result = (.nested = (.reference = left))
        \\    } else {
        \\        result = (.nested = (.reference = right))
        \\    }
        \\}
        \\relay_envelope := (.left: &Int32, .right: &Int32, .flag: Bool) -> (.result: Envelope) {
        \\    selected := select_envelope(left, right, flag)
        \\    result = selected
        \\}
        \\left_envelope := (.left: &Int32, .right: &Int32) -> (.result: Envelope) {
        \\    result = select_envelope(left, right, true)
        \\}
        \\relay_returned_field := (.left: &Int32, .right: &Int32, .flag: Bool) -> (.result: &Int32) {
        \\    selected := select_envelope(left, right, flag)
        \\    result = selected.nested.reference
        \\}
        \\Owned := (.value: Int32, .borrow: Borrow)
        \\implement Deinit#(Owned) (
        \\    .deinit = (.self: $&Owned) -> () {}
        \\)
        \\plain_identity := (.value: Int32) -> (.result: Int32) {
        \\    result = value
        \\}
        \\read_owner_field := (.source: &Owned) -> (.result: Int32) {
        \\    projected := &source&.value
        \\    result = plain_identity(projected&).result + 0
        \\}
        \\forward_owner_field := (.source: &Owned) -> (.result: Int32) {
        \\    result = read_owner_field(source)
        \\}
        \\return_owner := (.source: Owned) -> (.result: Owned) {
        \\    result = ~source
        \\}
        \\relay_owner := (.source: Owned) -> (.result: Owned) {
        \\    held := return_owner(~source)
        \\    forwarded := ~held
        \\    result = ~forwarded
        \\}
        \\drop_held := (.source: Owned) -> () {
        \\    held := return_owner(~source)
        \\}
        \\NestedOwner := (.inner: Owned)
        \\return_nested_owner := (.source: NestedOwner) -> (.result: NestedOwner) {
        \\    result = ~source
        \\}
        \\OwningChoice: Type = (..left(.reference: &Int32), ..right(.reference: &Int32), ..third(.reference: &Int32))
        \\implement Deinit#(OwningChoice) (
        \\    .deinit = (.self: $&OwningChoice) -> () {}
        \\)
        \\return_owning_choice := (.source: OwningChoice) -> (.result: OwningChoice) {
        \\    result = ~source
        \\}
        \\relay_owning_choice := (.source: OwningChoice) -> (.result: OwningChoice) {
        \\    held := return_owning_choice(~source)
        \\    match held {
        \\        ..left _ { result = ~held }
        \\        ..right _ { result = ~held }
        \\        ..third _ { result = ~held }
        \\    }
        \\}
        \\selected_owner_reference := (.source: OwningChoice) -> (.result: &Int32) {
        \\    held := return_owning_choice(~source)
        \\    match held {
        \\        ..left payload { result = payload.reference }
        \\        ..right payload { result = payload.reference }
        \\        ..third payload { result = payload.reference }
        \\    }
        \\}
        \\MutatingOwner := (.value: Int32)
        \\implement Deinit#(MutatingOwner) (
        \\    .deinit = (.self: $&MutatingOwner) -> () { self&.value = 0 }
        \\)
        \\return_mutating := (.source: MutatingOwner) -> (.result: MutatingOwner) {
        \\    result = ~source
        \\}
        \\drop_mutating := (.source: MutatingOwner) -> () {
        \\    held := return_mutating(~source)
        \\}
        \\Pair := (.left: Int32, .right: Int32)
        \\store_field := (.destination: $&Pair, .value: Int32) -> () {
        \\    destination&.left = value
        \\}
        \\store_element := (.destination: $&[2]Int32, .index: UIntNative, .value: Int32) -> () {
        \\    destination&[index] = value
        \\}
        \\pair := (.left: &Int32, .right: &Int32) -> (.result: Pair) {
        \\    result = (.left = left&, .right = right&)
        \\}
        \\main := () -> (.status_code: Int32) {
        \\    source :: Int32 = 42
        \\    status_code = forward(&source)
        \\    other :: Int32 = 0
        \\    status_code = update($&other, &source)
        \\    status_code = forward_readonly_copy($&other)
        \\    values :: [2]Int32 = (10, 20)
        \\    store_element($&values, 1, 21)
        \\    writable_pair :: Pair = (.left = 0, .right = 0)
        \\    store_field($&writable_pair, 1)
        \\    status_code = forward_element(&values, 1)
        \\    envelope: Envelope = (.nested = (.reference = &source))
        \\    status_code = forward_field(envelope)
        \\    status_code = forward_nested(envelope)
        \\    returned := relay_ref(&source, &other, true)
        \\    status_code = returned&
        \\    readonly_result := readonly_ref($&other)
        \\    status_code = readonly_result&
        \\    discard_reference(&source)
        \\    nested_reference := borrow_nested(envelope)
        \\    status_code = nested_reference&
        \\    returned_left := relay_left(&source, &other)
        \\    status_code = returned_left&
        \\    returned_envelope := relay_envelope(&source, &other, false)
        \\    status_code = returned_envelope.nested.reference&
        \\    fixed_envelope := left_envelope(&source, &other)
        \\    status_code = fixed_envelope.nested.reference&
        \\    returned_field := relay_returned_field(&source, &other, true)
        \\    status_code = returned_field&
        \\    owner: Owned = (.value = 7, .borrow = (.reference = &source))
        \\    status_code = forward_owner_field(&owner)
        \\    moved := relay_owner(~owner)
        \\    status_code = moved.borrow.reference&
        \\    another_owner: Owned = (.value = 8, .borrow = (.reference = &source))
        \\    drop_held(~another_owner)
        \\    inner: Owned = (.value = 8, .borrow = (.reference = &source))
        \\    nested: NestedOwner = (.inner = ~inner)
        \\    nested_result := return_nested_owner(~nested)
        \\    status_code = nested_result.inner.borrow.reference&
        \\    choice: OwningChoice = ..left(.reference = &source)
        \\    choice_result := relay_owning_choice(~choice)
        \\    match choice_result {
        \\        ..left payload { status_code = payload.reference& }
        \\        ..right payload { status_code = payload.reference& }
        \\        ..third payload { status_code = payload.reference& }
        \\    }
        \\    selected_reference := selected_owner_reference(~choice_result)
        \\    status_code = selected_reference&
        \\    mutating: MutatingOwner = (.value = 9)
        \\    drop_mutating(~mutating)
        \\    record := pair(&source, &other)
        \\}
        }},
        .check_graph = struct {
            fn check(graph: *const @import("global/graph.zig").GlobalSemanticGraph) !void {
                const Effect = @import("safety/effect_summary.zig").EffectSummary;
                var publisher = FunctionEffects.Publisher.init(allocator, graph);
                defer publisher.deinit();
                const generation: Effect.Value = .{ .generation = .{ .invocation = 0, .name = 0 } };
                const valid = [_]Effect.Value{
                    .{ .boolean = true }, .{ .boolean = false }, generation,           .{ .custody = null },
                    generation,           .{ .boolean = true },  .{ .boolean = true }, .{ .boolean = false },
                };
                const mapping = [_]u32{0} ** valid.len;
                for ([_][]const u8{ "forward", "forward_element", "forward_field", "forward_nested", "forward_owner_field", "forward_readonly_copy" }) |name| {
                    const function = for (graph.functions.items, 0..) |item, index| {
                        if (item.body != null and std.mem.eql(u8, graph.text(graph.declarationSourceName(item.declaration)), name))
                            break @as(@import("global/graph.zig").GlobalFunctionId, @enumFromInt(index));
                    } else return error.MissingEffectFunction;
                    const publication = try publisher.inferFlow(function);
                    // A projected read need not expose write authority or custody.
                    // Perturb the actual property, independent of its port index.
                    const ports = publication.effects.effects.items[0].ports;
                    try std.testing.expect(ports.len <= valid.len);
                    try std.testing.expectEqual(publication.inputs.len + 1, ports.len);
                    try std.testing.expect(ports[ports.len - 1].kind == .local_control);
                    const Kind = @TypeOf(ports[0].kind);
                    for ([_]?Kind{ null, .generation_snapshot, .read_authority, .occupancy, .backing_valid }, [_]?u32{
                        null,
                        FunctionEffects.DiagnosticSite.read_generation_step,
                        FunctionEffects.DiagnosticSite.read_authority_step,
                        FunctionEffects.DiagnosticSite.read_occupancy_step,
                        FunctionEffects.DiagnosticSite.read_backing_step,
                    }) |fault, expected_failure| {
                        const entry = try allocator.alloc(Effect.Value, ports.len);
                        defer allocator.free(entry);
                        for (ports, entry) |port, *value| value.* = switch (port.kind) {
                            .generation => generation,
                            .generation_snapshot => if (fault == port.kind) .{ .generation = .{ .invocation = 0, .name = 1 } } else generation,
                            .authority, .local_control => .{ .boolean = false },
                            .custody => .{ .custody = null },
                            .read_authority, .occupancy, .backing_valid => .{ .boolean = fault != port.kind },
                            else => return error.UnexpectedReadProperty,
                        };
                        var reached: usize = 0;
                        for (publication.effects.effects.items) |*effect| {
                            var output: [valid.len]Effect.Value = undefined;
                            switch (try effect.executeChecked(allocator, mapping[0..ports.len], entry, output[0..ports.len], 1)) {
                                .disabled => continue,
                                .normal => {
                                    try std.testing.expect(expected_failure == null);
                                    try std.testing.expect(output[ports.len - 1].boolean);
                                },
                                .failure => |id| {
                                    const diagnostic = publication.diagnostic_sites[@intFromEnum(id)];
                                    try std.testing.expectEqual(expected_failure, @as(?u32, diagnostic.step));
                                    try std.testing.expect(diagnostic.call != null);
                                },
                            }
                            reached += 1;
                        }
                        try std.testing.expect(reached != 0);
                    }
                }

                for ([_][]const u8{ "store_field", "store_element" }) |name| {
                    const store = for (graph.functions.items, 0..) |item, index| {
                        if (item.body != null and std.mem.eql(u8, graph.text(graph.declarationSourceName(item.declaration)), name))
                            break @as(@import("global/graph.zig").GlobalFunctionId, @enumFromInt(index));
                    } else return error.MissingEffectFunction;
                    const store_effect = try publisher.inferFlow(store);
                    for ([_]bool{ true, false }) |initialized| {
                        var store_entry = valid[0..7].*;
                        store_entry[0] = .{ .boolean = initialized };
                        store_entry[1] = .{ .boolean = true };
                        var reached = false;
                        for (store_effect.effects.effects.items) |*effect| {
                            var output: [7]Effect.Value = undefined;
                            switch (try effect.executeChecked(allocator, &([_]u32{0} ** output.len), &store_entry, &output, 1)) {
                                .disabled => continue,
                                .normal => {
                                    try std.testing.expect(initialized);
                                    try std.testing.expectEqualDeep(store_entry, output);
                                },
                                .failure => |id| {
                                    try std.testing.expect(!initialized);
                                    try std.testing.expectEqual(FunctionEffects.DiagnosticSite.write_occupancy_step, store_effect.diagnostic_sites[@intFromEnum(id)].step);
                                },
                            }
                            reached = true;
                        }
                        try std.testing.expect(reached);
                    }
                }

                const discard_reference = for (graph.functions.items, 0..) |item, index| {
                    if (item.body != null and std.mem.eql(u8, graph.text(graph.declarationSourceName(item.declaration)), "discard_reference"))
                        break @as(@import("global/graph.zig").GlobalFunctionId, @enumFromInt(index));
                } else return error.MissingEffectFunction;
                const discard_effect = try publisher.inferFlow(discard_reference);
                try std.testing.expectEqual(@as(usize, 0), discard_effect.outputs.len);
                var discard_entry = valid[0..7].*;
                // The input remains observed even when its returned copy is discarded.
                discard_entry[6] = .{ .boolean = false };
                var rejected_discard = false;
                for (discard_effect.effects.effects.items) |*effect| {
                    var output: [discard_entry.len]Effect.Value = undefined;
                    switch (try effect.executeChecked(allocator, &([_]u32{0} ** output.len), &discard_entry, &output, 1)) {
                        .disabled => {},
                        .normal => return error.ExpectedReadFailure,
                        .failure => |id| {
                            try std.testing.expectEqual(FunctionEffects.DiagnosticSite.read_backing_step, discard_effect.diagnostic_sites[@intFromEnum(id)].step);
                            rejected_discard = true;
                        },
                    }
                }
                try std.testing.expect(rejected_discard);

                const readonly_ref = for (graph.functions.items, 0..) |item, index| {
                    if (item.body != null and std.mem.eql(u8, graph.text(graph.declarationSourceName(item.declaration)), "readonly_ref"))
                        break @as(@import("global/graph.zig").GlobalFunctionId, @enumFromInt(index));
                } else return error.MissingEffectFunction;
                const readonly_effect = try publisher.inferFlow(readonly_ref);
                try std.testing.expect(readonly_effect.provesExactReference(readonly_effect.results[0], readonly_effect.inputs[0].binding));

                const borrow_nested = for (graph.functions.items, 0..) |item, index| {
                    if (item.body != null and std.mem.eql(u8, graph.text(graph.declarationSourceName(item.declaration)), "borrow_nested"))
                        break @as(@import("global/graph.zig").GlobalFunctionId, @enumFromInt(index));
                } else return error.MissingEffectFunction;
                const nested_effect = try publisher.inferFlow(borrow_nested);
                const nested_source = nested_effect.exactReferenceSource(nested_effect.results[0]) orelse return error.MissingEffectInput;
                const nested_path: []const @import("safety/place.zig").Projection = &.{ .{ .field = 0 }, .{ .field = 0 } };
                try std.testing.expectEqualDeep(nested_path, nested_source.projections);

                const left_envelope = for (graph.functions.items, 0..) |item, index| {
                    if (item.body != null and std.mem.eql(u8, graph.text(graph.declarationSourceName(item.declaration)), "left_envelope"))
                        break @as(@import("global/graph.zig").GlobalFunctionId, @enumFromInt(index));
                } else return error.MissingEffectFunction;
                const envelope_effect = try publisher.inferFlow(left_envelope);
                const envelope_source = envelope_effect.exactReferenceSourceAt(envelope_effect.results[0], nested_path) orelse return error.MissingEffectInput;
                try std.testing.expectEqual(envelope_effect.inputs[0].binding, envelope_source.binding);
                try std.testing.expectEqual(@as(usize, 0), envelope_source.projections.len);

                const relay_left = for (graph.functions.items, 0..) |item, index| {
                    if (item.body != null and std.mem.eql(u8, graph.text(graph.declarationSourceName(item.declaration)), "relay_left"))
                        break @as(@import("global/graph.zig").GlobalFunctionId, @enumFromInt(index));
                } else return error.MissingEffectFunction;
                const left_effect = try publisher.inferFlow(relay_left);
                try std.testing.expect(left_effect.provesExactReference(left_effect.results[0], left_effect.inputs[0].binding));
                try std.testing.expect(!left_effect.provesExactReference(left_effect.results[0], left_effect.inputs[4].binding));

                for ([_][]const u8{ "relay_ref", "relay_envelope", "relay_returned_field" }) |name| {
                    const relay = for (graph.functions.items, 0..) |item, index| {
                        if (item.body != null and std.mem.eql(u8, graph.text(graph.declarationSourceName(item.declaration)), name))
                            break @as(@import("global/graph.zig").GlobalFunctionId, @enumFromInt(index));
                    } else return error.MissingEffectFunction;
                    const returned = try publisher.inferFlow(relay);
                    try std.testing.expect(!returned.provesExactReference(returned.results[0], returned.inputs[0].binding));
                    try std.testing.expectEqual(@as(usize, 3), returned.outputs.len);
                    const projections: []const @import("safety/place.zig").Projection =
                        if (std.mem.eql(u8, name, "relay_envelope")) &.{ .{ .field = 0 }, .{ .field = 0 } } else &.{};
                    for (returned.outputs) |port| try std.testing.expectEqualDeep(projections, port.projections);
                    const reference_effect = &returned.effects.effects.items[0];
                    const input_count = returned.inputs.len;
                    try std.testing.expectEqual(input_count + returned.outputs.len, reference_effect.ports.len);
                    const reference_mapping = try allocator.alloc(u32, reference_effect.ports.len);
                    defer allocator.free(reference_mapping);
                    const reference_entry = try allocator.alloc(Effect.Value, reference_effect.ports.len);
                    defer allocator.free(reference_entry);
                    const result = try allocator.alloc(Effect.Value, reference_effect.ports.len);
                    defer allocator.free(result);
                    for ([_]bool{ true, false }) |flag| {
                        for (reference_effect.ports, reference_mapping, reference_entry) |port, *mapped, *slot| {
                            mapped.* = port.region;
                            slot.* = switch (port.kind) {
                                .generation, .generation_snapshot => .{ .generation = .{ .invocation = 0, .name = port.region } },
                                .reference_origin => .{ .reference_origin = port.region },
                                .custody => .{ .custody = null },
                                .control => .{ .boolean = flag },
                                .backing_valid => .{ .boolean = port.region == 0 },
                                else => .{ .boolean = true },
                            };
                        }
                        var reached = false;
                        for (returned.effects.effects.items) |*effect| {
                            switch (try effect.executeChecked(allocator, reference_mapping, reference_entry, result, 1)) {
                                .disabled => {},
                                .failure => return error.UnexpectedDiagnostic,
                                .normal => {
                                    const selected: u32 = if (flag) 0 else 1;
                                    try std.testing.expectEqual(selected, result[input_count].reference_origin);
                                    try std.testing.expectEqual(@as(u64, selected), result[input_count + 1].generation.name);
                                    try std.testing.expectEqual(flag, result[input_count + 2].boolean);
                                    reached = true;
                                },
                            }
                        }
                        try std.testing.expect(reached);
                    }
                }

                {
                    const relay_owner = for (graph.functions.items, 0..) |item, index| {
                        if (item.body != null and std.mem.eql(u8, graph.text(graph.declarationSourceName(item.declaration)), "relay_owner"))
                            break @as(@import("global/graph.zig").GlobalFunctionId, @enumFromInt(index));
                    } else return error.MissingEffectFunction;
                    const owner_effect = try publisher.inferFlow(relay_owner);
                    const owner_binding = owner_effect.inputs[0].binding;
                    try std.testing.expect(owner_effect.provesExactMovedInput(owner_binding));
                    try std.testing.expect(!owner_effect.provesExactMovedInput(owner_effect.results[0]));
                    try std.testing.expectEqual(@as(usize, 5), owner_effect.inputs.len);
                    try std.testing.expectEqual(@as(usize, 5), owner_effect.outputs.len);
                    const custody: Effect.Value = .{ .custody = 42 };
                    const vacant: Effect.Value = .{ .custody = null };
                    const occupied: Effect.Value = .{ .boolean = true };
                    const empty: Effect.Value = .{ .boolean = false };
                    const current_generation: Effect.Value = .{ .generation = .{ .invocation = 0, .name = 7 } };
                    const observed: Effect.Value = .{ .generation = .{ .invocation = 0, .name = 4 } };
                    const provenance: Effect.Value = .{ .reference_origin = 13 };
                    var normal_owner_exit = false;
                    for (owner_effect.effects.effects.items) |*effect| {
                        var output: [10]Effect.Value = undefined;
                        var regions: [10]u32 = undefined;
                        var owner_entry: [10]Effect.Value = undefined;
                        for (effect.ports, &regions, &owner_entry, 0..) |port, *mapped, *slot, coordinate| {
                            const is_input = coordinate < owner_effect.inputs.len;
                            mapped.* = if (port.region == owner_effect.inputs[2].property.region) provenance.reference_origin else port.region;
                            slot.* = switch (port.kind) {
                                .value_custody => if (is_input) custody else vacant,
                                .custody => vacant,
                                .value_occupied => if (is_input) occupied else empty,
                                .reference_origin => if (is_input) provenance else .{ .reference_origin = 0 },
                                .generation => current_generation,
                                .generation_snapshot => if (is_input) observed else current_generation,
                                .backing_valid => empty,
                                else => occupied,
                            };
                        }
                        switch (try effect.executeChecked(allocator, &regions, &owner_entry, &output, 1)) {
                            .disabled => continue,
                            .failure => return error.UnexpectedDiagnostic,
                            .normal => normal_owner_exit = true,
                        }
                        try std.testing.expectEqualDeep([_]Effect.Value{ vacant, empty }, output[0..2].*);
                        try std.testing.expectEqualDeep([_]Effect.Value{ custody, occupied, provenance, observed, empty }, output[5..10].*);
                        owner_entry[0] = vacant;
                        owner_entry[1] = empty;
                        switch (try effect.executeChecked(allocator, &regions, &owner_entry, &output, 1)) {
                            .failure => |id| try std.testing.expectEqual(FunctionEffects.DiagnosticSite.move_occupancy_step, owner_effect.diagnostic_sites[@intFromEnum(id)].step),
                            else => return error.ExpectedMoveFailure,
                        }
                    }
                    try std.testing.expect(normal_owner_exit);
                    for ([_][]const u8{ "return_nested_owner", "relay_owning_choice" }) |name| {
                        const function = for (graph.functions.items, 0..) |item, index| {
                            if (item.body != null and std.mem.eql(u8, graph.text(graph.declarationSourceName(item.declaration)), name))
                                break @as(@import("global/graph.zig").GlobalFunctionId, @enumFromInt(index));
                        } else return error.MissingEffectFunction;
                        const publication = try publisher.inferFlow(function);
                        try std.testing.expect(publication.provesExactMovedInput(publication.inputs[0].binding));
                        if (std.mem.eql(u8, name, "relay_owning_choice")) {
                            const left = publication.outputs[5];
                            const right = publication.outputs[8];
                            try std.testing.expectEqual(@as(u32, 0), left.projections[0].variant);
                            try std.testing.expectEqual(@as(u32, 1), right.projections[0].variant);
                            try std.testing.expect(left.property.region != right.property.region);
                        }
                    }
                    const selected = for (graph.functions.items, 0..) |item, index| {
                        if (item.body != null and std.mem.eql(u8, graph.text(graph.declarationSourceName(item.declaration)), "selected_owner_reference"))
                            break @as(@import("global/graph.zig").GlobalFunctionId, @enumFromInt(index));
                    } else return error.MissingEffectFunction;
                    const selection = try publisher.inferFlow(selected);
                    try std.testing.expectEqual(@as(usize, 3), selection.outputs.len);
                    for (0..3) |variant| {
                        var normal: usize = 0;
                        for (selection.effects.effects.items) |*effect| {
                            var input_storage: [40]Effect.Value = undefined;
                            var output_storage: [40]Effect.Value = undefined;
                            var region_storage: [40]u32 = undefined;
                            try std.testing.expect(effect.ports.len <= input_storage.len);
                            const entry = input_storage[0..effect.ports.len];
                            const output = output_storage[0..effect.ports.len];
                            const regions = region_storage[0..effect.ports.len];
                            for (effect.ports, entry, regions, 0..) |port, *slot, *region, coordinate| {
                                region.* = port.region + 100;
                                slot.* = switch (port.kind) {
                                    .variant_tag => .{ .boolean = selection.inputs[coordinate].projections[0].variant == variant },
                                    .reference_origin => .{ .reference_origin = port.region + 100 },
                                    .generation, .generation_snapshot => observed,
                                    .custody, .value_custody => custody,
                                    else => occupied,
                                };
                            }
                            switch (try effect.executeChecked(allocator, regions, entry, output, 1)) {
                                .disabled => continue,
                                .failure => return error.UnexpectedDiagnostic,
                                .normal => normal += 1,
                            }
                            const origin = for (selection.inputs) |port| {
                                if (port.property.kind == .generation and port.projections[0].variant == variant)
                                    break port.property.region + 100;
                            } else return error.MissingVariantOrigin;
                            try std.testing.expectEqual(origin, output[selection.inputs.len].reference_origin);
                        }
                        try std.testing.expectEqual(@as(usize, 1), normal);
                    }
                    const drop_held = for (graph.functions.items, 0..) |item, index| {
                        if (item.body != null and std.mem.eql(u8, graph.text(graph.declarationSourceName(item.declaration)), "drop_held"))
                            break @as(@import("global/graph.zig").GlobalFunctionId, @enumFromInt(index));
                    } else return error.MissingEffectFunction;
                    const dropped = try publisher.inferFlow(drop_held);
                    var saw_drop = false;
                    for (dropped.effects.effects.items) |*effect| {
                        const output = try allocator.alloc(Effect.Value, effect.ports.len);
                        defer allocator.free(output);
                        const regions = try allocator.alloc(u32, effect.ports.len);
                        defer allocator.free(regions);
                        const drop_entry = try allocator.alloc(Effect.Value, effect.ports.len);
                        defer allocator.free(drop_entry);
                        for (effect.ports, regions, drop_entry) |port, *mapped, *slot| {
                            mapped.* = port.region;
                            slot.* = switch (port.kind) {
                                .value_custody => custody,
                                .custody => vacant,
                                .reference_origin => provenance,
                                .generation, .generation_snapshot => observed,
                                else => occupied,
                            };
                        }
                        switch (try effect.executeChecked(allocator, regions, drop_entry, output, 1)) {
                            .disabled => {},
                            .failure => return error.UnexpectedDiagnostic,
                            .normal => {
                                try std.testing.expectEqualDeep([_]Effect.Value{ vacant, empty }, output[0..2].*);
                                saw_drop = true;
                            },
                        }
                    }
                    try std.testing.expect(saw_drop);
                    const drop_mutating = for (graph.functions.items, 0..) |item, index| {
                        if (item.body != null and std.mem.eql(u8, graph.text(graph.declarationSourceName(item.declaration)), "drop_mutating"))
                            break @as(@import("global/graph.zig").GlobalFunctionId, @enumFromInt(index));
                    } else return error.MissingEffectFunction;
                    const mutating_cleanup = try publisher.inferFlow(drop_mutating);
                    try std.testing.expectEqual(@as(usize, 1), mutating_cleanup.effects.effects.items.len);
                    const effect = &mutating_cleanup.effects.effects.items[0];
                    try std.testing.expect(effect.exitIsBooleanConstant(1, false));
                }

                const pair = for (graph.functions.items, 0..) |item, index| {
                    if (item.body != null and std.mem.eql(u8, graph.text(graph.declarationSourceName(item.declaration)), "pair"))
                        break @as(@import("global/graph.zig").GlobalFunctionId, @enumFromInt(index));
                } else return error.MissingEffectFunction;
                const pair_effect = try publisher.inferFlow(pair);
                const occupied: Effect.Value = .{ .boolean = true };
                const unavailable: Effect.Value = .{ .boolean = false };
                const empty: Effect.Value = .{ .custody = null };
                // The first field lacks read authority, while the second
                // has ended backing. Only the first error is reachable.
                const pair_entry = [_]Effect.Value{
                    occupied,   unavailable, generation,  empty,
                    occupied,   unavailable, generation,  empty,
                    generation, unavailable, occupied,    generation,
                    occupied,   unavailable, unavailable,
                };
                const pair_mapping = [_]u32{ 0, 0, 0, 0, 1, 1, 1, 1, 0, 0, 0, 1, 1, 1, 2 };
                var pair_failed = false;
                for (pair_effect.effects.effects.items) |*effect| {
                    var output: [pair_entry.len]Effect.Value = undefined;
                    switch (try effect.executeChecked(allocator, &pair_mapping, &pair_entry, &output, 1)) {
                        .disabled => {},
                        .normal => return error.ExpectedReadFailure,
                        .failure => |id| {
                            const diagnostic = pair_effect.diagnostic_sites[@intFromEnum(id)];
                            try std.testing.expectEqual(FunctionEffects.DiagnosticSite.read_authority_step, diagnostic.step);
                            pair_failed = true;
                        },
                    }
                }
                try std.testing.expect(pair_failed);

                const update = for (graph.functions.items, 0..) |item, index| {
                    if (item.body != null and std.mem.eql(u8, graph.text(graph.declarationSourceName(item.declaration)), "update"))
                        break @as(@import("global/graph.zig").GlobalFunctionId, @enumFromInt(index));
                } else return error.MissingEffectFunction;
                const updating = try publisher.inferFlow(update);
                const AccessCase = struct { aliases: bool, writable: bool = true, backing: bool = true, stale: bool = false, failure: ?u32 = null };
                for ([_]AccessCase{
                    .{ .aliases = true },
                    .{ .aliases = false, .failure = FunctionEffects.DiagnosticSite.read_occupancy_step },
                    .{ .aliases = true, .writable = false, .failure = FunctionEffects.DiagnosticSite.write_authority_step },
                    .{ .aliases = true, .backing = false, .failure = FunctionEffects.DiagnosticSite.write_backing_step },
                    .{ .aliases = true, .stale = true, .failure = FunctionEffects.DiagnosticSite.read_generation_step },
                }) |scenario| {
                    const vacant: Effect.Value = .{ .boolean = false };
                    const writable: Effect.Value = .{ .boolean = scenario.writable };
                    const backing: Effect.Value = .{ .boolean = scenario.backing };
                    const readable: Effect.Value = .{ .boolean = true };
                    const empty_custody: Effect.Value = .{ .custody = null };
                    const observed = if (scenario.stale)
                        Effect.Value{ .generation = .{ .invocation = 0, .name = 1 } }
                    else
                        generation;
                    const entry = [_]Effect.Value{
                        vacant,     writable, generation, empty_custody,
                        vacant,     writable, generation, empty_custody,
                        generation, readable, backing,    observed,
                        readable,   readable, vacant,
                    };
                    const source_region: u32 = if (scenario.aliases) 0 else 1;
                    const regions = [_]u32{ 0, 0, 0, 0, source_region, source_region, source_region, source_region, 0, 0, 0, source_region, source_region, source_region, 2 };
                    var reached: usize = 0;
                    for (updating.effects.effects.items) |*effect| {
                        var output: [entry.len]Effect.Value = undefined;
                        switch (try effect.executeChecked(allocator, &regions, &entry, &output, 1)) {
                            .disabled => continue,
                            .normal => {
                                try std.testing.expectEqual(@as(?u32, null), scenario.failure);
                                try std.testing.expect(output[0].boolean);
                                try std.testing.expect(output[4].boolean);
                                try std.testing.expect(output[14].boolean);
                            },
                            .failure => |id| {
                                const diagnostic = updating.diagnostic_sites[@intFromEnum(id)];
                                try std.testing.expectEqual(scenario.failure, @as(?u32, diagnostic.step));
                            },
                        }
                        reached += 1;
                    }
                    try std.testing.expect(reached != 0);
                }
            }
        }.check,
    });
}

test "sparse compositional graph preserves a returned choice tag across a call" {
    const allocator = std.testing.allocator;
    var environment = try Environment.init(allocator, std.testing.io);
    defer environment.deinit();
    _ = try environment.check(.{
        .name = "choice_effect_result",
        .files = &.{.{ .path = "main.rg", .code =
        \\Outcome: Type = (..ok Int32, ..failed)
        \\select := (.flag: Bool) -> (.result: Outcome) {
        \\    if flag { result = ..ok 42 } else { result = ..failed }
        \\}
        \\forward := (.outcome: Outcome) -> (.result: Outcome) {
        \\    result = outcome
        \\    return
        \\}
        \\is_ok := (.outcome: Outcome) -> (.result: Bool) {
        \\    match forward(outcome) {
        \\        ..ok captured {
        \\            payload := captured
        \\            result = true
        \\        }
        \\        ..failed { result = false }
        \\    }
        \\}
        \\check := (.flag: Bool) -> (.result: Bool) {
        \\    outcome := select(flag)
        \\    forwarded := forward(outcome)
        \\    result = is_ok(forwarded)
        \\}
        \\main := () -> () {
        \\    if check(true) {} else { abort }
        \\}
        }},
        .check_graph = struct {
            fn check(graph: *const @import("global/graph.zig").GlobalSemanticGraph) !void {
                var publisher = FunctionEffects.Publisher.init(allocator, graph);
                defer publisher.deinit();
                const function = for (graph.functions.items, 0..) |item, index| {
                    if (item.body != null and std.mem.eql(u8, graph.text(graph.declarationSourceName(item.declaration)), "check"))
                        break @as(@import("global/graph.zig").GlobalFunctionId, @enumFromInt(index));
                } else return error.MissingEffectFunction;
                const publication = try publisher.inferFlow(function);
                const main = for (graph.functions.items, 0..) |item, index| {
                    if (item.body != null and std.mem.eql(u8, graph.text(graph.declarationSourceName(item.declaration)), "main"))
                        break @as(@import("global/graph.zig").GlobalFunctionId, @enumFromInt(index));
                } else return error.MissingEffectFunction;
                const caller = try publisher.inferFlow(main);
                try std.testing.expectEqual(@as(usize, 1), caller.effects.effects.items.len);
                try std.testing.expect(caller.effects.effects.items[0].identity);
                for ([_]bool{ false, true }) |flag| {
                    var normal: usize = 0;
                    for (publication.effects.effects.items) |*effect| {
                        var output: [2]bool = undefined;
                        switch (effect.execute(&.{ 0, 1 }, &[_]bool{ flag, false }, &output, 0)) {
                            .disabled => {},
                            .failure => return error.UnexpectedDiagnostic,
                            .normal => {
                                normal += 1;
                                try std.testing.expectEqual(flag, output[1]);
                            },
                        }
                    }
                    try std.testing.expectEqual(@as(usize, 1), normal);
                }
            }
        }.check,
    });
}

test "production compositional safety requires a live opaque anchor without retiring its container" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\Pair := (.left: Int32, .right: Int32)
        \\clear := (.self: $&Pair) -> () {
        \\    trusted_opaque_mark_empty(.storage = $&self&.left)
        \\}
        \\main := () -> (.status_code: Int32) {
        \\    pair :: Pair = (.left = 1, .right = 42)
        \\    old ::= $&pair
    ;
    try std.testing.expectEqual(@as(i128, 42), try environment.execute(.{
        .name = "live_projected_anchor",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n    clear(.self = old)\n    status_code = old&.right\n}" }},
    }, .{}));
    _ = try environment.check(.{
        .name = "expired_projected_anchor",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n" ++ (
            \\    other :: Pair
            \\    relocate(.source = $&pair, .destination = $&other)
            \\    clear(.self = old)
            \\    status_code = 0
            \\}
        ) }},
        .diagnostic = .{ .message = "reference observes an expired storage generation" },
    });
    const owner =
        \\Item := (.number: Int32)
        \\implement Deinit#(Item) (.deinit = (.self: $&Item) -> () {})
        \\clear := (.domain: $&Item) -> () { trusted_opaque_mark_empty(.storage = domain) }
        \\main := () -> () {
        \\    item :: Item = (.number = 1)
        \\    deinit(.self = $&item)
    ;
    _ = try environment.check(.{
        .name = "retired_root_domain",
        .files = &.{.{ .path = "main.rg", .code = owner ++ "\n    trusted_opaque_mark_empty(.storage = $&item)\n}" }},
        .diagnostic = .{ .message = "opaque storage requires a live domain owner" },
    });
    _ = try environment.check(.{
        .name = "retired_root_domain_call",
        .files = &.{.{ .path = "main.rg", .code = owner ++ "\n    clear(.domain = $&item)\n}" }},
        .diagnostic = .{ .message = "opaque storage requires a live domain owner" },
    });
}

test "production compositional safety transports nested optional references through two calls" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const box = "Box := (.other: ?&Int32, .item: ?&Int32)\n";
    const by_value =
        \\forward := (.box: Box) -> (.result: Box) { result = box }
        \\relay := (.box: Box) -> (.result: Box) { result = forward(box) }
    ;
    const borrowed =
        \\forward := (.box: &Box) -> (.result: ?&Int32) { result = box&.item }
        \\relay := (.box: &Box) -> (.result: ?&Int32) { result = forward(box) }
    ;
    const main =
        \\main := () -> (.status_code: Int32 = 0) {
        \\    source :: Int32 = 42
    ;
    const present = main ++ "\n    box: Box = (.other = ..none, .item = ..some(.value = &source))\n";
    const absent = main ++ "\n    box: Box = (.other = ..some(.value = &source), .item = ..none)\n";
    const copy =
        \\    returned ::= relay(box)
        \\    selected ::= returned.item
    ;
    const read =
        \\    match selected { ..none { status_code = 7 } ..some payload { status_code = payload.value& } }
        \\}
    ;
    const retire = "\n    destination :: Int32\n    relocate($&source, $&destination)\n";
    inline for (.{ by_value, borrowed }, .{ copy, "    selected ::= relay(&box)" }, .{ "value", "borrow" }) |helpers, select, mode| {
        const prefix = box ++ helpers ++ "\n";
        try std.testing.expectEqual(@as(i128, 42), try environment.execute(.{
            .name = "nested_present_" ++ mode,
            .files = &.{.{ .path = "main.rg", .code = prefix ++ present ++ select ++ "\n" ++ read }},
        }, .{}));
        try std.testing.expectEqual(@as(i128, 7), try environment.execute(.{
            .name = "nested_absent_" ++ mode,
            .files = &.{.{ .path = "main.rg", .code = prefix ++ absent ++ select ++ retire ++ read }},
        }, .{}));
        _ = try environment.check(.{
            .name = "nested_expired_" ++ mode,
            .files = &.{.{ .path = "main.rg", .code = prefix ++ present ++ select ++ retire ++ read }},
            .diagnostic = .{ .message = "reference observes an expired storage generation" },
        });
    }
}

test "compositional stores capture a structural RHS before installing any field" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\Item := (.ref: &Int32)
        \\implement Deinit#(Item) (.deinit = (.self: $&Item) -> () {})
        \\Box := (.a: &Int32, .b: &Int32, .c: &Int32)
        \\main := () -> (.status_code: Int32 = 0) {
        \\    p :: Int32 = 1
        \\    q :: Int32 = 2
        \\    r :: Int32 = 3
        \\    x :: Item = (.ref = &r)
        \\    box :: Box = (.a = &p, .b = &q, .c = &p)
    ;
    // Reading x.ref checks its owner's custody between the two swapped
    // projections. No sibling may see an earlier field of the new box.
    const swap = "\n    box = (.b = box.a, .c = x.ref, .a = box.b)\n";
    const read =
        \\    if box.a& != 2 or box.b& != 1 or box.c& != 3 { abort }
        \\}
    ;
    try std.testing.expectEqual(@as(i128, 0), try environment.execute(.{
        .name = "capture_and_swap",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ swap ++ read }},
    }, .{}));
    inline for (.{ "p", "q", "r" }, .{ "b& != 1", "a& != 2", "c& != 3" }) |expired, marker| {
        _ = try environment.check(.{
            .name = "capture_and_swap_expired_" ++ expired,
            .files = &.{.{ .path = "main.rg", .code = prefix ++ swap ++ "    dst :: Int32\n    relocate($&" ++ expired ++ ", $&dst)\n" ++ read }},
            .diagnostic = .{ .message = "reference observes an expired storage generation", .marker = marker },
        });
    }
    _ = try environment.check(.{
        .name = "capture_and_swap_dead_source",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n    deinit(.self = $&x)" ++ swap ++ read }},
        .diagnostic = .{ .message = "cannot read an uninitialized value", .marker = "ref, .a = box.b)" },
    });
}

test "production compositional safety replaces a record from a snapshot of its fields" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\Box := (.number: Int32, .other: ?&Int32, .item: ?&Int32)
        \\read := (.box: &Box) -> (.result: ?&Int32) { result = box&.item }
        \\main := () -> (.status_code: Int32 = 0) {
        \\    source :: Int32 = 42
        \\    box :: Box = (.number = 1, .other = ..none, .item = ..some(.value = &source))
    ;
    const replace =
        \\    next :: Int32 = 8
        \\    box = (.number = 2, .other = ..none, .item = ..some(.value = &next))
    ;
    const select = "\n    selected ::= read(&box)\n";
    const read =
        \\    match selected { ..none { abort } ..some payload { status_code = payload.value& } }
        \\}
    ;
    try std.testing.expectEqual(@as(i128, 42), try environment.execute(.{
        .name = "record_saved_payload",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ select ++ replace ++ "\n" ++ read }},
    }, .{}));
    try std.testing.expectEqual(@as(i128, 8), try environment.execute(.{
        .name = "record_new_payload",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n" ++ replace ++ select ++ read }},
    }, .{}));
    _ = try environment.check(.{
        .name = "record_old_envelope",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n    saved ::= &box\n" ++ replace ++ "\n    status_code = saved&.number\n}" }},
        .diagnostic = .{ .message = "reference observes an expired storage generation" },
    });

    // A sequential swap would leave both fields pointing at next, hiding
    // the expired source (or rejecting the valid read after next moves).
    const swap = "\n    box = (.number = 3, .other = box.item, .item = box.other)\n";
    const swapped = prefix ++ "\n    next :: Int32 = 8\n    box = (.number = 2, .other = ..some(.value = &source), .item = ..some(.value = &next))" ++ swap ++ select;
    try std.testing.expectEqual(@as(i128, 42), try environment.execute(.{
        .name = "record_swap",
        .files = &.{.{ .path = "main.rg", .code = swapped ++ "    destination :: Int32\n    relocate($&next, $&destination)\n" ++ read }},
    }, .{}));
    _ = try environment.check(.{
        .name = "record_swap_expired",
        .files = &.{.{ .path = "main.rg", .code = swapped ++ "    destination :: Int32\n    relocate($&source, $&destination)\n" ++ read }},
        .diagnostic = .{ .message = "reference observes an expired storage generation" },
    });
}

test "production compositional safety reads a copied choice field only while its owner and version survive" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\Item := (.digit: Int32)
        \\implement Deinit#(Item) (.deinit = (.self: $&Item) -> () {})
        \\Pair := (.left: Item, .right: Item)
        \\read := (.input: ?&Item) -> (.result: Int32) {
        \\    match input { ..some item { result = item.value&.digit } ..none { result = 0 } }
        \\}
        \\implement Deinit#(Pair) (.deinit = (.self: $&Pair) -> () {
        \\    saved: ?&Item = ..some(.value = &self&.left)
        \\    copied ::= saved
    ;
    const suffix =
        \\    answer ::= read(.input = copied)
        \\    if answer != 42 { abort }
        \\    deinit(.self = $&self&.left)
        \\})
        \\main := () -> (.status_code: Int32 = 0) {
        \\    pair: Pair = (.left = (.digit = 42), .right = (.digit = 2))
        \\}
    ;
    const live = prefix ++ "\n    deinit(.self = $&self&.right)\n";
    try std.testing.expectEqual(@as(i128, 0), try environment.execute(.{
        .name = "stored_field",
        .files = &.{.{ .path = "main.rg", .code = live ++ suffix }},
    }, .{}));
    _ = try environment.check(.{
        .name = "stored_field_destroyed",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n" ++ (
            \\    deinit(.self = $&self&.left)
            \\    answer ::= read(.input = copied)
            \\    if answer != 42 { abort }
            \\    deinit(.self = $&self&.right)
            \\})
            \\main := () -> (.status_code: Int32 = 0) {
            \\    pair: Pair = (.left = (.digit = 42), .right = (.digit = 2))
            \\}
        ) }},
        .diagnostic = .{ .message = "reference observes an expired storage generation" },
    });
    _ = try environment.check(.{
        .name = "stored_field_reinitialized",
        .files = &.{.{ .path = "main.rg", .code = live ++ (
            \\    current ::= $&self&.left
            \\    deinit(.self = current)
            \\    current&= (.digit = 42)
        ) ++ "\n" ++ suffix }},
        .diagnostic = .{ .message = "reference observes an expired storage generation" },
    });
}

test "production compositional safety preserves live siblings after lexical field destruction" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\Item := (.counter: $&Int32, .digit: Int32)
        \\implement Deinit#(Item) (.deinit = (.self: $&Item) -> () {
        \\    self&.counter& = self&.counter& * 10 + self&.digit
        \\})
        \\Pair := (.left: Item, .right: Item)
        \\main := () -> (.status_code: Int32) {
        \\    count :: Int32 = 0
        \\    if true {
        \\        pair :: Pair = (.left = (.counter = $&count, .digit = 4), .right = (.counter = $&count, .digit = 2))
        \\        left_view := &pair.left.digit
        \\        right_view := &pair.right.digit
        \\        deinit(.self = $&pair.right)
    ;
    const finish = "\n    }\n    status_code = count\n}";
    try std.testing.expectEqual(@as(i128, 24), try environment.execute(.{
        .name = "partial_cleanup_order",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n        if pair.left.digit != 4 { abort }\n        if left_view&!= 4 { abort }" ++ finish }},
    }, .{}));
    inline for (.{
        .{ "stale", "digit ::= right_view&", "reference observes an expired storage generation" },
        .{ "again", "deinit(.self = $&pair.right)", "cannot destroy a value in an empty slot" },
        .{ "read", "digit ::= pair.right.digit", "cannot read an uninitialized value" },
        .{ "write", "pair.right.digit = 3", "cannot write a field or element of an uninitialized value" },
        .{ "move", "moved ::= ~pair", "cannot move a value from an empty slot" },
    }) |case| {
        _ = try environment.check(.{
            .name = "partial_cleanup_" ++ case[0],
            .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n        " ++ case[1] ++ finish }},
            .diagnostic = .{ .message = case[2] },
        });
    }
}

test "production compositional safety consumes only the projected owner" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const declaration =
        \\Item := (.counter: $&Int32, .digit: Int32)
        \\implement Deinit#(Item) (.deinit = (.self: $&Item) -> () {
        \\    self&.counter& = self&.counter& * 10 + self&.digit
        \\})
        \\Pair := (.left: Item, .right: Item)
        \\destroy_left := (.p: $&Pair) -> () { deinit(.self = $&p&.left) }
        \\implement Deinit#(Pair) (.deinit = (.self: $&Pair) -> () {
    ;
    const prefix = declaration ++ "\n    alias ::= self\n    destroy_left(.p = self)";
    const suffix =
        \\    deinit(.self = $&self&.right)
        \\})
        \\Box := (.pair: Pair)
        \\implement Deinit#(Box) (.deinit = (.self: $&Box) -> () { deinit(.self = $&self&.pair) })
        \\main := () -> (.status_code: Int32) {
        \\    count :: Int32 = 0
        \\    if true {
        \\        pair: Pair = (.left = (.counter = $&count, .digit = 4), .right = (.counter = $&count, .digit = 2))
        \\        moved: Box = (.pair = ~pair)
        \\    }
        \\    status_code = count
        \\}
    ;
    try std.testing.expectEqual(@as(i128, 42), try environment.execute(.{
        .name = "field_cleanup_order",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n    read ::= alias&.right.digit\n" ++ suffix }},
    }, .{}));
    try std.testing.expectEqual(@as(i128, 42), try environment.execute(.{
        .name = "empty_domain_keeps_remaining_cleanup",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n    trusted_opaque_mark_empty(.storage = self)\n" ++ suffix }},
    }, .{}));
    const domain = declaration ++ "\n    alias ::= $&self&.left\n    destroy_left(.p = self)\n";
    try std.testing.expectEqual(@as(i128, 42), try environment.execute(.{
        .name = "live_sibling_domain",
        .files = &.{.{ .path = "main.rg", .code = domain ++ "    trusted_opaque_mark_empty(.storage = $&self&.right)\n" ++ suffix }},
    }, .{}));
    _ = try environment.check(.{
        .name = "retired_owner_domain",
        .files = &.{.{ .path = "main.rg", .code = domain ++ "    trusted_opaque_mark_empty(.storage = $&self&.left)\n" ++ suffix }},
        .diagnostic = .{ .message = "opaque storage requires a live domain owner", .marker = "trusted_opaque_mark_empty" },
    });
    _ = try environment.check(.{
        .name = "expired_domain_observation",
        .files = &.{.{ .path = "main.rg", .code = domain ++ "    trusted_opaque_mark_empty(.storage = alias)\n" ++ suffix }},
        .diagnostic = .{ .message = "reference observes an expired storage generation", .marker = "alias)\n" },
    });
    const destroy_borrow = declaration ++ "\n    alias ::= $&self&.left\n    deinit(.self = alias)\n";
    try std.testing.expectEqual(@as(i128, 42), try environment.execute(.{
        .name = "destroy_borrowed_field",
        .files = &.{.{ .path = "main.rg", .code = destroy_borrow ++ "    read ::= self&.right.digit\n" ++ suffix }},
    }, .{}));
    const destroy_copy = declaration ++ "\n    alias ::= $&self&.left\n    copy ::= alias\n    deinit(.self = copy)\n";
    try std.testing.expectEqual(@as(i128, 42), try environment.execute(.{
        .name = "destroy_copied_borrow",
        .files = &.{.{ .path = "main.rg", .code = destroy_copy ++ suffix }},
    }, .{}));
    _ = try environment.check(.{
        .name = "destroy_again_through_original_borrow",
        .files = &.{.{ .path = "main.rg", .code = destroy_copy ++ "    deinit(.self = alias)\n" ++ suffix }},
        .diagnostic = .{ .message = "reference observes an expired storage generation" },
    });
    inline for (.{
        .{ "again", "deinit(.self = $&self&.left)", "cannot destroy a value in an empty slot" },
        .{ "read", "read ::= alias&.digit", "cannot read an uninitialized value" },
    }) |case| {
        _ = try environment.check(.{
            .name = "destroy_borrowed_field_" ++ case[0],
            .files = &.{.{ .path = "main.rg", .code = destroy_borrow ++ "    " ++ case[1] ++ "\n" ++ suffix }},
            .diagnostic = .{ .message = case[2] },
        });
    }
    const use_projection = "\n    destroy_left(.p = self)\n    read ::= alias&.digit\n" ++ suffix;
    const through_copies = declaration ++ "\n    first ::= self\n    copy ::= first\n    alias ::= &copy&.";
    try std.testing.expectEqual(@as(i128, 42), try environment.execute(.{
        .name = "field_cleanup_copied_sibling",
        .files = &.{.{ .path = "main.rg", .code = through_copies ++ "right" ++ use_projection }},
    }, .{}));
    _ = try environment.check(.{
        .name = "field_cleanup_copied_owner",
        .files = &.{.{ .path = "main.rg", .code = through_copies ++ "left" ++ use_projection }},
        .diagnostic = .{ .message = "reference observes an expired storage generation" },
    });
    try std.testing.expectEqual(@as(i128, 42), try environment.execute(.{
        .name = "field_cleanup_borrowed_sibling",
        .files = &.{.{ .path = "main.rg", .code = declaration ++ "\n    alias ::= &self&.right" ++ use_projection }},
    }, .{}));
    inline for (.{ .{ "readonly", "&" }, .{ "mutable", "$&" } }) |borrow| {
        _ = try environment.check(.{
            .name = "field_cleanup_borrowed_" ++ borrow[0],
            .files = &.{.{ .path = "main.rg", .code = declaration ++ "\n    alias ::= " ++ borrow[1] ++ "self&.left" ++ use_projection }},
            .diagnostic = .{ .message = "reference observes an expired storage generation" },
        });
    }
    inline for (.{
        .{ "double", "deinit(.self = $&self&.left)", "cannot destroy a value in an empty slot" },
        .{ "read", "read ::= alias&.left.digit", "cannot read an uninitialized value" },
        .{ "write", "self&.left.digit = 3", "cannot write a field or element of an uninitialized value" },
    }) |case| {
        _ = try environment.check(.{
            .name = "field_cleanup_" ++ case[0],
            .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n    " ++ case[1] ++ "\n" ++ suffix }},
            .diagnostic = .{ .message = case[2] },
        });
    }
}

test "production compositional safety requires explicit cleanup and skips subsequent lexical cleanup" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\Owner := (.counter: $&Int32)
        \\implement Deinit#(Owner) (.deinit = (.self: $&Owner) -> () {
        \\    self&.counter& = self&.counter& + 1
        \\})
        \\main := () -> (.status_code: Int32) {
        \\    count :: Int32 = 0
        \\    observed :: Int32 = 0
        \\    if true {
        \\        item :: Owner = (.counter = $&count)
    ;
    const finish =
        \\        deinit(.self = $&item)
        \\        observed = count
        \\    }
        \\    status_code = observed * 10 + count
        \\}
    ;
    try std.testing.expectEqual(@as(i128, 11), try environment.execute(.{
        .name = "explicit_cleanup_once",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n" ++ finish }},
    }, .{}));
    inline for (.{ "deinit(.self = $&item)", "moved ::= ~item" }, .{ "twice", "after_move" }) |before, name| {
        _ = try environment.check(.{
            .name = "explicit_cleanup_" ++ name,
            .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n        " ++ before ++ "\n" ++ finish }},
            .diagnostic = .{ .message = "cannot destroy a value in an empty slot" },
        });
    }
}

test "production compositional safety composes nested field cleanup in declaration order" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    try std.testing.expectEqual(@as(i128, 42), try environment.execute(.{
        .name = "nested_cleanup_order",
        .files = &.{.{ .path = "main.rg", .code =
        \\Item := (.counter: $&Int32, .digit: Int32)
        \\implement Deinit#(Item) (.deinit = (.self: $&Item) -> () {
        \\    self&.counter& = self&.counter& * 10 + self&.digit
        \\})
        \\Child := (.item: Item)
        \\Pair := (.left: Child, .right: Child)
        \\main := () -> (.status_code: Int32) {
        \\    count :: Int32 = 0
        \\    if true {
        \\        pair: Pair = (.left = (.item = (.counter = $&count, .digit = 4)), .right = (.item = (.counter = $&count, .digit = 2)))
        \\        moved ::= ~pair
        \\    }
        \\    status_code = count
        \\}
        }},
    }, .{}));

    const prefix =
        \\Item := (.n: &Int32)
        \\implement Deinit#(Item) (.deinit = (.self: $&Item) -> () { read ::= self&.n& })
        \\Child := (.item: Item)
        \\Pair := (.left: Child, .right: Child)
        \\main := () -> () {
        \\    a :: Int32 = 1
        \\    b :: Int32 = 2
        \\    pair: Pair = (.left = (.item = (.n = &a)), .right = (.item = (.n = &b)))
    ;
    inline for (.{ "a", "b" }) |source| {
        _ = try environment.check(.{
            .name = "nested_cleanup_expired_" ++ source,
            .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n    c :: Int32\n    relocate(.source = $&" ++ source ++ ", .destination = $&c)\n}" }},
            .diagnostic = .{ .message = "reference observes an expired storage generation", .marker = "& })" },
        });
    }
}

test "production compositional safety transports independent owners through a choice and a call" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\Item := (.borrow: &Int32)
        \\implement Deinit#(Item) (.deinit = (.self: $&Item) -> () {})
        \\Pair := (.left: Item, .right: Item)
        \\implement Deinit#(Pair) (.deinit = (.self: $&Pair) -> () {})
        \\pack := (.left: Item, .right: Item) -> (.result: Errable#(Pair, (..bad))) {
    ;
    const call =
        \\}
        \\relay := (.source: Pair) -> (.result: Pair) { result = ~source }
        \\main := () -> (.status_code: Int32) {
        \\    a :: Int32 = 12
        \\    b :: Int32 = 30
        \\    first: Item = (.borrow = &a)
        \\    second: Item = (.borrow = &b)
        \\    attempt ::= pack(.left = ~first, .right = ~second)
    ;
    const use =
        \\    match attempt {
        \\        ..error _ { status_code = 0 }
        \\        ..ok ~owner {
        \\            moved ::= relay(.source = ~owner)
        \\            status_code = moved.left.borrow& + moved.right.borrow&
        \\        }
        \\    }
        \\}
    ;
    const pack = "    result = ..ok(.left = ~left, .right = ~right)\n";
    const start = prefix ++ "\n" ++ pack ++ call ++ "\n";
    try std.testing.expectEqual(@as(i128, 42), try environment.execute(.{
        .name = "owner_pair",
        .files = &.{.{ .path = "main.rg", .code = start ++ use }},
        .check_graph = struct {
            fn check(graph: *const @import("global/graph.zig").GlobalSemanticGraph) !void {
                const allocator = std.testing.allocator;
                var publisher = FunctionEffects.Publisher.init(allocator, graph);
                defer publisher.deinit();
                const pack_fn = for (graph.functions.items, 0..) |item, index| {
                    if (item.body != null and std.mem.eql(u8, graph.text(graph.declarationSourceName(item.declaration)), "pack"))
                        break @as(@import("global/graph.zig").GlobalFunctionId, @enumFromInt(index));
                } else return error.MissingEffectFunction;
                const pair = try publisher.inferFlow(pack_fn);
                var returned = false;
                for (pair.effects.effects.items) |*effect| {
                    if (!effect.has_normal_exit) continue;
                    returned = true;
                    var expected: [2]u32 = undefined;
                    var count: usize = 0;
                    for (pair.inputs, 0..) |port, coordinate| {
                        if (port.property.kind != .value_custody) continue;
                        expected[count] = @intCast(coordinate);
                        count += 1;
                        try std.testing.expect(try effect.exitProvesVacantCustody(allocator, coordinate, null));
                    }
                    try std.testing.expectEqual(2, count);
                    var seen = [_]bool{ false, false };
                    for (pair.outputs, pair.inputs.len..) |port, coordinate| {
                        if (port.property.kind != .value_custody) continue;
                        if (port.projections.len == 0) {
                            try std.testing.expect(try effect.exitProvesFreshCustody(allocator, coordinate, null));
                            continue;
                        }
                        const field = port.projections[port.projections.len - 1].field;
                        try std.testing.expectEqual(expected[field], effect.exitEntryCoordinate(coordinate).?);
                        seen[field] = true;
                    }
                    try std.testing.expect(seen[0] and seen[1]);
                }
                try std.testing.expect(returned);
            }
        }.check,
    }, .{}));
    _ = try environment.check(.{
        .name = "owner_pair_duplicate",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n    result = ..ok(.left = ~left, .right = ~left)\n" ++ call ++ "\n" ++ use }},
        .diagnostic = .{ .message = "cannot move a value from an empty slot" },
    });
    inline for (.{ "a", "b" }) |field| {
        _ = try environment.check(.{
            .name = "owner_pair_expired_" ++ field,
            .files = &.{.{ .path = "main.rg", .code = start ++ "    other :: Int32\n    relocate(.source = $&" ++ field ++ ", .destination = $&other)\n" ++ use }},
            .diagnostic = .{ .message = "reference observes an expired storage generation" },
        });
    }
}

test "production compositional safety moves observations with custody into a result variant" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\Item := (.borrow: &Int32)
        \\implement Deinit#(Item) (.deinit = (.self: $&Item) -> () {})
        \\Box := (.item: Item)
        \\implement Deinit#(Box) (.deinit = (.self: $&Box) -> () {})
        \\pack := (.source: &Int32) -> (.result: Errable#(Box, (..bad))) {
        \\    item: Item = (.borrow = source)
        \\    result = ..ok(.item = ~item)
    ;
    const call =
        \\}
        \\main := () -> (.status_code: Int32) {
        \\    number :: Int32 = 42
        \\    attempt ::= pack(.source = &number)
    ;
    const use =
        \\    match attempt {
        \\        ..error _ { status_code = 0 }
        \\        ..ok ~owner { status_code = owner.item.borrow& }
        \\    }
        \\}
    ;
    try std.testing.expectEqual(@as(i128, 42), try environment.execute(.{
        .name = "packed_borrow",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n" ++ call ++ "\n" ++ use }},
    }, .{}));
    _ = try environment.check(.{
        .name = "packed_moved_source",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n    read ::= item.borrow&\n" ++ call ++ "\n" ++ use }},
        .diagnostic = .{ .message = "cannot read an uninitialized value" },
    });
    _ = try environment.check(.{
        .name = "packed_expired_borrow",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n" ++ call ++ "\n" ++ (
            \\    other :: Int32
            \\    relocate(.source = $&number, .destination = $&other)
        ) ++ "\n" ++ use }},
        .diagnostic = .{ .message = "reference observes an expired storage generation" },
    });
}

test "production compositional safety packs fresh nested owners" {
    const allocator = std.testing.allocator;
    var environment = try Environment.init(allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\Item := (.number: Int32)
        \\implement Deinit#(Item) (
        \\    .deinit = (.self: $&Item) -> () {}
        \\)
        \\make := (.number: Int32) -> (.result: Item) { result = (.number = number) }
        \\Pair := (.left: Item, .right: Item)
        \\implement Deinit#(Pair) (
        \\    .deinit = (.self: $&Pair) -> () {}
        \\)
        \\main := () -> () {
        \\    first ::= make(2)
    ;
    const suffix =
        \\    pair: Pair = (.left = make(1), .right = make(first.number))
        \\}
    ;
    _ = try environment.check(.{
        .name = "nested_owner",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n" ++ suffix }},
    });
    _ = try environment.check(.{
        .name = "nested_owner_uninitialized",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n    moved ::= ~first\n" ++ suffix }},
        .diagnostic = .{ .message = "cannot read an uninitialized value" },
    });
}

test "production compositional safety creates and moves lexical owners" {
    const allocator = std.testing.allocator;
    var environment = try Environment.init(allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\Owner := (.number: Int32)
        \\implement Deinit#(Owner) (
        \\    .deinit = (.self: $&Owner) -> () { self&.number = self&.number + 1 }
        \\)
        \\make := () -> (.result: Owner) {
        \\    value: Owner = (.number = 7)
        \\    result = ~value
        \\}
        \\forward := (.value: Owner) -> (.result: Owner) {
        \\    result = ~value
        \\}
        \\main := () -> (.status_code: Int32 = 0) {
        \\    first ::= make()
        \\    second ::= make()
        \\    moved ::= forward(~first)
    ;
    const positive = prefix ++ "\n" ++
        \\    other ::= forward(~second)
        \\    index :: Int32 = 0
        \\    while index < 25 {
        \\        current ::= make()
        \\        transferred ::= forward(~current)
        \\        index = index + 1
        \\    }
        \\}
    ;
    try std.testing.expectEqual(@as(i128, 0), try environment.execute(.{
        .name = "lexical_owner_acquisition",
        .files = &.{.{ .path = "main.rg", .code = positive }},
    }, .{}));
    const negative = prefix ++ "\n    other ::= forward(~first)\n}";
    _ = try environment.check(.{
        .name = "lexical_owner_repeated_move",
        .files = &.{.{ .path = "main.rg", .code = negative }},
        .diagnostic = .{ .message = "cannot move a value from an empty slot" },
    });
}

test "production compositional safety checks local owner field occupancy" {
    const allocator = std.testing.allocator;
    var environment = try Environment.init(allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\Owner := (.number: Int32)
        \\implement Deinit#(Owner) (
        \\    .deinit = (.self: $&Owner) -> () {}
        \\)
        \\main := () -> (.status_code: Int32) {
        \\    original: Owner = (.number = 42)
        \\    moved ::= ~original
    ;
    try std.testing.expectEqual(@as(i128, 42), try environment.execute(.{
        .name = "read_initialized_local_owner_field",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n    status_code = moved.number\n}" }},
    }, .{}));
    _ = try environment.check(.{
        .name = "read_moved_local_owner_field",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n    status_code = original.number\n}" }},
        .diagnostic = .{ .message = "cannot read an uninitialized value" },
    });
}

test "production compositional safety constructs a borrowed owner directly in a result" {
    const allocator = std.testing.allocator;
    var environment = try Environment.init(allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\Owner := (.number: Int32, .borrow: &Int32)
        \\implement Deinit#(Owner) (
        \\    .deinit = (.self: $&Owner) -> () {}
        \\)
        \\make := (.source: &Int32) -> (.result: Owner) {
        \\    result = (.number = 7, .borrow = source)
        \\}
        \\main := () -> (.status_code: Int32) {
        \\    source: Int32 = 42
        \\    original := make(&source)
        \\    moved ::= ~original
    ;
    try std.testing.expectEqual(@as(i128, 42), try environment.execute(.{
        .name = "owner_result_observation",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n    status_code = moved.borrow&\n}" }},
    }, .{}));
    _ = try environment.check(.{
        .name = "owner_result_moved",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n    status_code = original.borrow&\n}" }},
        .diagnostic = .{ .message = "cannot read an uninitialized value" },
    });
}

test "production compositional safety composes cleanup of a receiver with borrowed fields" {
    const allocator = std.testing.allocator;
    var environment = try Environment.init(allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\Owner := (.number: Int32, .borrow: &Int32)
        \\implement Deinit#(Owner) (
    ;
    const suffix =
        \\)
        \\forward := (.owner: Owner) -> (.result: Owner) { result = ~owner }
        \\drop := (.source: &Int32) -> () {
        \\    owner: Owner = (.number = 7, .borrow = source)
        \\    first := forward(~owner)
        \\    second := forward(~first)
        \\}
        \\main := () -> (.status_code: Int32) {
        \\    source: Int32 = 42
        \\    drop(&source)
        \\    status_code = source
        \\}
    ;
    try std.testing.expectEqual(@as(i128, 42), try environment.execute(.{
        .name = "cleanup_preserves_borrowed_storage",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n    .deinit = (.self: $&Owner) -> () { self&.number = 0 }\n" ++ suffix }},
    }, .{}));
    try std.testing.expectEqual(@as(i128, 42), try environment.execute(.{
        .name = "cleanup_requires_borrowed_storage",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n    .deinit = (.self: $&Owner) -> () { self&.number = self&.borrow& }\n" ++ suffix }},
    }, .{}));
    const expired =
        \\)
        \\main := () -> () {
        \\    source :: Int32 = 42
        \\    target :: Int32
        \\    owner: Owner = (.number = 7, .borrow = &source)
        \\    moved ::= ~owner
        \\    relocate(.source = $&source, .destination = $&target)
        \\}
    ;
    _ = try environment.check(.{
        .name = "cleanup_ignores_unused_expired_borrow",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n    .deinit = (.self: $&Owner) -> () { self&.number = 0 }\n" ++ expired }},
    });
    _ = try environment.check(.{
        .name = "cleanup_reads_expired_borrow",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n    .deinit = (.self: $&Owner) -> () { self&.number = self&.borrow& }\n" ++ expired }},
        .diagnostic = .{ .message = "reference observes an expired storage generation" },
    });
}

test "compositional moves keep the selected owner and its captured destructor inputs together" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\drops :: Int32 = 0
        \\Owner := (.number: Int32, .borrow: &Int32)
        \\implement Deinit#(Owner) (.deinit = (.self: $&Owner) -> () {
        \\    drops = drops + self&.borrow&
        \\})
        \\forward := (.value: Owner) -> (.result: Owner) { result = ~value }
        \\route := (.value: Owner) -> (.result: Owner) {
        \\    local ::= ~value
        \\    view := $&local
        \\    via := view
        \\
    ;
    const live =
        \\
        \\}
        \\consume := (.p: &Int32) -> () {
        \\    first: Owner = (.number = 7, .borrow = p)
        \\    selected := route(.value = ~first)
        \\    if selected.number != 7 { abort }
        \\}
        \\main := () -> (.status_code: Int32) {
        \\    num: Int32 = 31
        \\    consume(.p = &num)
        \\    status_code = drops
        \\}
    ;
    const expired =
        \\
        \\}
        \\main := () -> () {
        \\    p :: Int32 = 31
        \\    target :: Int32
        \\    first: Owner = (.number = 7, .borrow = &p)
        \\    selected := route(.value = ~first)
        \\    relocate(.source = $&p, .destination = $&target)
        \\}
    ;
    inline for (.{ "~local", "~[$&local]&", "~via&", "forward(.value = ~via&).result" }, 0..) |selection, index| {
        const route = prefix ++ "    result = " ++ selection;
        try std.testing.expectEqual(@as(i128, 31), try environment.execute(.{
            .name = std.fmt.comptimePrint("owner_carrier_{d}", .{index}),
            .files = &.{.{ .path = "main.rg", .code = route ++ live }},
        }, .{}));
        _ = try environment.check(.{
            .name = std.fmt.comptimePrint("owner_expired_capture_{d}", .{index}),
            .files = &.{.{ .path = "main.rg", .code = route ++ expired }},
            .diagnostic = .{ .message = "reference observes an expired storage generation", .marker = "&\n})" },
        });
    }
    inline for (.{ "second ::= ~local", "second ::= ~view&", "second ::= forward(.value = ~via&).result", "deinit(.self = $&local)" }, 0..) |take, index| {
        _ = try environment.check(.{
            .name = std.fmt.comptimePrint("owner_expired_place_{d}", .{index}),
            .files = &.{.{ .path = "main.rg", .code = prefix ++ take ++ "\n    result = ~via&" ++ live }},
            .diagnostic = .{ .message = "reference observes an expired storage generation", .marker = "~via&\n}" },
        });
    }
}

test "compositional cleanup follows the surviving owner across call boundaries and aliasing" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\Owner := (.number: Int32, .borrow: &Int32)
        \\implement Deinit#(Owner) (.deinit = (.self: $&Owner) -> () { self&.number = self&.borrow& })
        \\pick := (.x: Owner, .y: Owner, .first: Bool) -> (.result: Owner) {
        \\    a ::= ~x
        \\    b ::= ~y
        \\    if first { result = ~a } else { result = ~b }
        \\}
        \\wrap := (.x: Owner, .y: Owner, .first: Bool) -> (.result: Owner) {
        \\    result = pick(~x, ~y, first)
        \\}
        \\hold := (.item: Owner) -> (.result: Owner) { result = ~item }
        \\create := (.p: &Int32) -> (.result: Owner) { result = (.number = 1, .borrow = p) }
        \\main := () -> () {
        \\    p :: Int32 = 42
        \\    q :: Int32 = 9
        \\    target :: Int32
    ;
    // The other owner has already run its destructor when p expires.
    // Two calls to the same producer must still have distinct results.
    inline for (.{ "pick", "wrap", "nested", "created" }, 0..) |call, index| {
        inline for (.{ "true", "false" }, 0..) |first, selection| {
            inline for (.{ "p", "q" }, 0..) |second, capture| {
                const stale = selection == 0 or capture == 0;
                const named = "\n    x: Owner = (.number = 1, .borrow = &p)\n    y: Owner = (.number = 2, .borrow = &" ++ second ++ ")\n    z := ";
                const transfer = switch (index) {
                    0, 1 => named ++ call ++ "(~x, ~y, " ++ first ++ ")",
                    2 => named ++ "hold(pick(~x, ~y, " ++ first ++ "))",
                    3 => "\n    z := hold(pick(create(&p), create(&" ++ second ++ "), " ++ first ++ "))",
                    else => unreachable,
                };
                _ = try environment.check(.{
                    .name = "owner_selection_" ++ call ++ first ++ second,
                    .files = &.{.{ .path = "main.rg", .code = prefix ++ transfer ++
                        "\n    relocate(.source = $&p, .destination = $&target)\n}" }},
                    .diagnostic = if (stale) .{ .message = "reference observes an expired storage generation", .marker = "& })" } else null,
                });
            }
        }
    }
}

test "compositional anonymous owners account for cleanup of the selected value and the remainder" {
    const allocator = std.testing.allocator;
    var environment = try Environment.init(allocator, std.testing.io);
    defer environment.deinit();
    var status: i128 = undefined;
    _ = try environment.inspectModule(allocator, "tests/feature_tests/ownership/425_anonymous_owner_cleanup", null, .{ .limits = .{}, .result = &status }, null);
    try std.testing.expectEqual(@as(i128, 0), status);
    _ = try environment.checkModule(allocator, "tests/feature_tests/ownership/426X_anonymous_owner_expired_remainder", .{
        .message = "reference observes an expired storage generation",
        .marker = "&\n    }",
    });
}

test "compositional extraction consumes exactly the selected subtree at operand evaluation" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const schema =
        \\Item := (.capture: &Int32, .weight: Int32)
        \\implement Deinit#(Item) (.deinit = (.self: $&Item) -> () { self&.weight = self&.capture& })
        \\Pair := (.left: Item, .right: Item)
        \\take := (.p: $&Pair) -> (.out: Item) { out = ~p&.left }
        \\pull := (.p: $&Item) -> (.out: Item) { out = ~p& }
        \\through := (.p: $&Pair) -> (.out: Item) { out = pull($&p&.left) }
        \\relay := (.p: $&Item) -> (.out: Item) { out = pull(p) }
        \\pass := (.item: Item) -> (.out: Item) { out = ~item }
        \\both := (.x: Item, .y: Item) -> () {
        \\    a ::= ~x
        \\    b ::= ~y
        \\}
        \\main := () -> () {
        \\    p :: Int32 = 1
        \\    q :: Int32 = 2
        \\
    ;
    const pair = schema ++
        \\    pair :: Pair = (
        \\        .left = (.capture = &p, .weight = 10)
        \\        .right = (.capture = &q, .weight = 20)
        \\    )
        \\    saved ::= &pair.left.weight
        \\    sibling ::= &pair.right.weight
        \\
    ;
    inline for (.{
        "pass(~pair.left)",
        "pass(take($&pair))",
        "pass(pull($&pair.left))",
        "pass(through($&pair))",
        "pass(relay(copy))",
    }, 0..) |take, index| {
        const code = pair ++ "    view ::= $&pair.left\n    copy ::= view\n    item ::= " ++ take ++ "\n";
        const label = std.fmt.comptimePrint("extract_{d}", .{index});
        _ = try environment.check(.{
            .name = label ++ "_live",
            .files = &.{.{ .path = "main.rg", .code = code ++ "    n ::= sibling&\n}" }},
        });
        _ = try environment.check(.{
            .name = label ++ "_stale",
            .files = &.{.{ .path = "main.rg", .code = code ++ "    n ::= saved&\n}" }},
            .diagnostic = .{ .message = "reference observes an expired storage generation", .marker = "saved&" },
        });
        _ = try environment.check(.{
            .name = label ++ "_incomplete",
            .files = &.{.{ .path = "main.rg", .code = code ++ "    all ::= ~pair\n}" }},
            .diagnostic = .{ .message = "cannot move a value from an empty slot", .marker = "~pair\n}" },
        });
    }
    _ = try environment.check(.{
        .name = "extract_expired_container",
        .files = &.{.{ .path = "main.rg", .code = pair ++
            \\    view ::= $&pair.left
            \\    all ::= ~pair
            \\    item ::= pull(view)
            \\}
        }},
        .diagnostic = .{ .message = "reference observes an expired storage generation", .marker = "~p& }" },
    });
    _ = try environment.check(.{
        .name = "extract_expired_field",
        .files = &.{.{ .path = "main.rg", .code = pair ++
            \\    view ::= $&pair.left
            \\    first ::= pull(view)
            \\    again ::= pull(view)
            \\}
        }},
        .diagnostic = .{ .message = "reference observes an expired storage generation", .marker = "~p& }" },
    });
    _ = try environment.check(.{
        .name = "extract_distinct_arguments",
        .files = &.{.{ .path = "main.rg", .code = pair ++ "    both(~pair.left, ~pair.right)\n}" }},
    });
    _ = try environment.check(.{
        .name = "extract_alias_arguments",
        .files = &.{.{ .path = "main.rg", .code = pair ++ "    both(~pair.left, take($&pair))\n}" }},
        .diagnostic = .{ .message = "cannot move a value from an empty slot", .marker = "~p&.left" },
    });
    _ = try environment.check(.{
        .name = "extract_whole",
        .files = &.{.{ .path = "main.rg", .code = schema ++
            \\    one :: Item = (.capture = &p, .weight = 1)
            \\    before ::= &one.weight
            \\    item ::= pull($&one)
            \\    n ::= before&
            \\}
        }},
        .diagnostic = .{ .message = "reference observes an expired storage generation", .marker = "before&" },
    });
}

test "production compositional safety rejects cleanup borrowing mutable module storage" {
    const allocator = std.testing.allocator;
    var environment = try Environment.init(allocator, std.testing.io);
    defer environment.deinit();
    _ = try environment.check(.{
        .name = "nonlocal_cleanup_effect",
        .files = &.{.{ .path = "main.rg", .code =
        \\counter :: Int32 = 0
        \\increment := (.p: $&Int32) -> () { p& = p& + 1 }
        \\Owner := (.number: Int32)
        \\implement Deinit#(Owner) (
        \\    .deinit = (.self: $&Owner) -> () { increment($&counter) }
        \\)
        \\main := () -> () {
        \\    value: Owner = (.number = 7)
        \\}
        }},
        .diagnostic = .{ .message = "does not yet support the reachable cleanup effects", .marker = "$&counter" },
    });
}

test "compositional first initialization is a lexical grant independent of occupancy" {
    const allocator = std.testing.allocator;
    var environment = try Environment.init(allocator, std.testing.io);
    defer environment.deinit();
    var status: i128 = undefined;
    _ = try environment.inspectModule(allocator, "tests/feature_tests/basics/92_first_initialization", null, .{ .limits = .{}, .result = &status }, null);
    try std.testing.expectEqual(@as(i128, 0), status);

    const main = "main := () -> () {\n    selected: Int32\n    ";
    inline for (.{
        "selected = 2\n    selected = 3",
        "selected = 2\n    previous ::= ~selected\n    selected = 3",
        "i :: Int32 = 0\n    while i < 2 { selected = 3\n        i = i + 1\n    }",
    }, 0..) |body, index| {
        _ = try environment.check(.{
            .name = std.fmt.comptimePrint("first_initialization_{d}", .{index}),
            .files = &.{.{ .path = "main.rg", .code = main ++ body ++ "\n}" }},
            .diagnostic = .{ .message = "binding 'selected' is constant and cannot be reassigned after initialization", .file = "main.rg", .marker = "selected = 3", .exact = true },
        });
    }
    _ = try environment.check(.{
        .name = "late_initialization_read",
        .files = &.{.{ .path = "main.rg", .code = main ++ "copy ::= selected\n}" }},
        .diagnostic = .{ .message = "cannot read an uninitialized value", .file = "main.rg" },
    });
}

test "compositional execution loan check closes an unopened lexical slot on early return" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const source =
        \\read := (.cell: &Int32) -> (.result: Int32) { result = cell& }
        \\conditional := (.skip: Bool) -> (.number: Int32 = 0) {
        \\    if skip { return }
        \\    local :: Int32 = 7
        \\    number = read(&local)
        \\}
        \\main := () -> (.status_code: Int32) {
        \\    status_code = conditional(true) + conditional(false)
        \\}
    ;
    try std.testing.expectEqual(@as(i128, 7), try environment.execute(.{
        .name = "early_exit_before_borrow",
        .files = &.{.{ .path = "main.rg", .code = source }},
    }, .{}));
}

test "production compositional safety composes borrows of lexical storage" {
    const allocator = std.testing.allocator;
    var environment = try Environment.init(allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\read_value := (.source: &Int32) -> (.result: Int32) {
        \\    result = source&
        \\}
        \\read_pair := (.source: &Int32) -> (.borrow: &Int32, .number: Int32) {
        \\    borrow = source
        \\    number = source&
        \\}
        \\write_value := (.destination: $&Int32, .value: Int32) -> () {
        \\    destination& = value
        \\}
        \\main := () -> (.status_code: Int32) {
        \\    value :: Int32
        \\    alias := $&value
        \\    observer := &value
    ;
    const positive = prefix ++ "\n    write_value(.destination = alias, .value = 7)\n    status_code = read_pair(observer).number\n}";
    try std.testing.expectEqual(@as(i128, 7), try environment.execute(.{
        .name = "lexical_borrow_initialized_by_call",
        .files = &.{.{ .path = "main.rg", .code = positive }},
    }, .{}));
    const negative = prefix ++ "\n    status_code = read_value(&value)\n}";
    _ = try environment.check(.{
        .name = "lexical_borrow_uninitialized_read",
        .files = &.{.{ .path = "main.rg", .code = negative }},
        .diagnostic = .{ .message = "cannot read an uninitialized value" },
    });
    _ = try environment.check(.{
        .name = "lexical_borrow_uninitialized_read_with_discarded_result",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n    read_value(observer)\n    status_code = 0\n}" }},
        .diagnostic = .{ .message = "cannot read an uninitialized value" },
    });
    _ = try environment.check(.{
        .name = "lexical_borrow_after_relocation",
        .files = &.{.{ .path = "main.rg", .code =
        \\main := () -> (.status_code: Int32) {
        \\    source :: Int32 = 42
        \\    destination :: Int32
        \\    old := &source
        \\    relocate(.source = $&source, .destination = $&destination)
        \\    status_code = old&
        \\}
        }},
        .diagnostic = .{ .message = "reference observes an expired storage generation" },
    });
}

test "production compositional safety rejects returning a lexical loan" {
    const allocator = std.testing.allocator;
    var environment = try Environment.init(allocator, std.testing.io);
    defer environment.deinit();
    _ = try environment.check(.{
        .name = "escaping_lexical_borrow",
        .files = &.{.{ .path = "main.rg", .code =
        \\escape := () -> (.result: &Int32) {
        \\    value: Int32 = 7
        \\    result = &value
        \\}
        \\main := () -> (.status_code: Int32) {
        \\    borrowed := escape()
        \\    status_code = borrowed&
        \\}
        }},
        .diagnostic = .{ .message = "observation depends on storage that cannot escape this function" },
    });
}

test "production compositional safety preserves returned lexical loans through calls" {
    const allocator = std.testing.allocator;
    var environment = try Environment.init(allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\forward := (.source: &Int32) -> (.result: &Int32) { result = source }
        \\read_value := (.source: &Int32) -> (.result: Int32) { result = source& }
    ;
    _ = try environment.check(.{
        .name = "return_lexical_loan_to_caller",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n" ++
            \\main := () -> (.status_code: Int32) {
            \\    value: Int32 = 7
            \\    first := forward(&value)
            \\    second := forward(first)
            \\    status_code = read_value(second)
            \\}
        }},
    });
    _ = try environment.check(.{
        .name = "read_uninitialized_through_returned_loan",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n" ++
            \\main := () -> (.status_code: Int32) {
            \\    value :: Int32
            \\    first := forward(&value)
            \\    second := forward(first)
            \\    status_code = read_value(second)
            \\}
        }},
        .diagnostic = .{ .message = "cannot read an uninitialized value" },
    });
    try std.testing.expectEqual(@as(i128, 7), try environment.execute(.{
        .name = "capture_vacant_lexical_storage",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n" ++
            \\Record := (.loan: &Int32)
            \\main := () -> (.status_code: Int32) {
            \\    value :: Int32
            \\    stored: Record = (.loan = &value)
            \\    value = 7
            \\    status_code = read_value(stored.loan)
            \\}
        }},
    }, .{}));
    _ = try environment.check(.{
        .name = "read_expired_through_returned_loan",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n" ++
            \\main := () -> (.status_code: Int32) {
            \\    value :: Int32 = 7
            \\    vacant :: Int32
            \\    first := forward(&value)
            \\    second := forward(first)
            \\    relocate(.source = $&value, .destination = $&vacant)
            \\    status_code = read_value(second)
            \\}
        }},
        .diagnostic = .{ .message = "reference observes an expired storage generation" },
    });
    try std.testing.expectEqual(@as(i128, 9), try environment.execute(.{
        .name = "returned_loan_with_evaluated_argument",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n" ++
            \\add_value := (.source: &Int32, .offset: Int32) -> (.result: Int32) { result = source& + offset }
            \\main := () -> (.status_code: Int32) {
            \\    value: Int32 = 7
            \\    offset: Int32 = 2
            \\    loan := forward(&value)
            \\    sum := add_value(.source = loan, .offset = offset)
            \\    status_code = sum
            \\}
        }},
    }, .{}));
    try std.testing.expectEqual(@as(i128, 9), try environment.execute(.{
        .name = "returned_loan_in_condition",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n" ++
            \\check_source := (.source: &Int32) -> (.result: Bool) {
            \\    copy := source&
            \\    result = true
            \\}
            \\main := () -> (.status_code: Int32) {
            \\    value: Int32 = 7
            \\    loan := forward(&value)
            \\    if check_source(loan) { status_code = 9 } else { status_code = 1 }
            \\}
        }},
    }, .{}));
    _ = try environment.check(.{
        .name = "escape_lexical_loan_after_forwarding",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n" ++
            \\escape := () -> (.result: &Int32) {
            \\    value: Int32 = 7
            \\    first := forward(&value)
            \\    result = first
            \\}
            \\main := () -> (.status_code: Int32) {
            \\    loan := escape()
            \\    status_code = read_value(loan)
            \\}
        }},
        .diagnostic = .{ .message = "observation depends on storage that cannot escape this function" },
    });
}

test "production compositional safety reads the selected storage of a returned observation" {
    const allocator = std.testing.allocator;
    var environment = try Environment.init(allocator, std.testing.io);
    defer environment.deinit();
    const definitions =
        \\Record := (.reference: &Int32)
        \\select := (.left: &Int32, .right: &Int32, .flag: Bool) -> (.result: Record) {
        \\    if flag { result = (.reference = left) } else { result = (.reference = right) }
        \\}
        \\relay := (.left: &Int32, .right: &Int32, .flag: Bool) -> (.result: Record) {
        \\    result = select(left, right, flag)
        \\}
    ;
    const prefix = definitions ++ "\n" ++
        \\main := () -> (.status_code: Int32) {
        \\    initialized: Int32 = 42
        \\    vacant :: Int32
    ;
    const suffix =
        \\    copied: Record = (.reference = selected.reference)
        \\    status_code = copied.reference&
        \\}
    ;
    try std.testing.expectEqual(@as(i128, 42), try environment.execute(.{
        .name = "selected_returned_record_reference",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n    selected := relay(&initialized, &vacant, true)\n" ++ suffix }},
    }, .{}));
    const dynamic_reader = definitions ++ "\n" ++
        \\forward_ref := (.source: &Int32) -> (.result: &Int32) { result = source }
        \\read_value := (.source: &Int32) -> (.result: Int32) { result = source& }
        \\read_selected := (.left: &Int32, .right: &Int32, .flag: Bool) -> (.result: Int32) {
        \\    selected := relay(left, right, flag)
        \\    alias := forward_ref(selected.reference)
        \\    result = read_value(alias)
        \\}
    ;
    const dynamic_main = dynamic_reader ++ "\n" ++
        \\main := () -> (.status_code: Int32) {
        \\    left: Int32 = 42
        \\    right :: Int32
    ;
    try std.testing.expectEqual(@as(i128, 42), try environment.execute(.{
        .name = "symbolic_origin_read",
        .files = &.{.{ .path = "main.rg", .code = dynamic_main ++ "\n    status_code = read_selected(&left, &right, true)\n}\n" }},
    }, .{}));
    _ = try environment.check(.{
        .name = "symbolic_origin_read_uninitialized",
        .files = &.{.{ .path = "main.rg", .code = dynamic_main ++ "\n    status_code = read_selected(&left, &right, false)\n}\n" }},
        .diagnostic = .{ .message = "cannot read an uninitialized value" },
    });
    const after_move = dynamic_reader ++ "\n" ++
        \\probe := (.flag: Bool) -> (.result: Int32) {
        \\    left: Int32 = 42
        \\    right :: Int32 = 7
        \\    vacant :: Int32
        \\    selected := relay(&left, &right, flag)
        \\    relocate(.source = $&right, .destination = $&vacant)
        \\    result = read_value(selected.reference)
        \\}
    ;
    _ = try environment.check(.{
        .name = "symbolic_origin_read_expired",
        .files = &.{.{ .path = "main.rg", .code = after_move ++ "\nmain := () -> (.status_code: Int32) { status_code = probe(false) }\n" }},
        .diagnostic = .{ .message = "reference observes an expired storage generation" },
    });
    const probe = definitions ++ "\n" ++
        \\probe := (.flag: Bool) -> (.status_code: Int32) {
    ;
    const entry =
        \\}
        \\main := () -> (.status_code: Int32) { status_code = probe(false) }
    ;
    const read_selected = "\n    selected := relay(&value, &value, flag)\n    copied: Record = (.reference = selected.reference)\n    status_code = copied.reference&\n";
    try std.testing.expectEqual(@as(i128, 42), try environment.execute(.{
        .name = "aliased_returned_record_reference",
        .files = &.{.{ .path = "main.rg", .code = probe ++ "\n    value: Int32 = 42" ++ read_selected ++ entry }},
    }, .{}));
    _ = try environment.check(.{
        .name = "aliased_returned_record_reference_is_uninitialized",
        .files = &.{.{ .path = "main.rg", .code = probe ++ "\n    value :: Int32" ++ read_selected ++ entry }},
        .diagnostic = .{ .message = "cannot read an uninitialized value" },
    });
    _ = try environment.check(.{
        .name = "selected_returned_record_reference_is_uninitialized",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n    selected := relay(&initialized, &vacant, false)\n" ++ suffix }},
        .diagnostic = .{ .message = "cannot read an uninitialized value" },
    });
}

test "compositional nested results keep the selected observation with or without a binding" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\Pair := (.other: &Int32, .selected: &Int32)
        \\select := (.left: &Int32, .right: &Int32, .flag: Bool) -> (.result: &Int32) {
        \\    if flag { result = left } else { result = right }
        \\}
        \\pair := (.left: &Int32, .right: &Int32, .flag: Bool) -> (.result: Pair) {
        \\    result = (.other = right, .selected = select(left, right, flag))
        \\}
        \\ignore := (.unused: Int32) -> () {}
        \\main := () -> (.status_code: Int32) {
        \\    live: Int32 = 42
        \\    empty :: Int32
    ;
    inline for (.{ true, false }) |named| {
        const save = if (named) "\n    saved := pair(&live, &empty, true)\n" else "\n";
        const value = if (named) "saved" else "pair(&live, &empty, true)";
        try std.testing.expectEqual(@as(i128, 42), try environment.execute(.{
            .name = if (named) "named_result" else "nested_result",
            .files = &.{.{ .path = "main.rg", .code = prefix ++ save ++ "    status_code = " ++ value ++ ".selected&\n}" }},
        }, .{}));
        _ = try environment.check(.{
            .name = if (named) "unused_named_read" else "unused_nested_read",
            .files = &.{.{ .path = "main.rg", .code = prefix ++ save ++ "    ignore(" ++ value ++ ".other&)\n    status_code = 0\n}" }},
            .diagnostic = .{ .message = "cannot read an uninitialized value" },
        });
    }
    _ = try environment.check(.{
        .name = "nested_selected_empty",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n    status_code = select(&live, &empty, false)&\n}" }},
        .diagnostic = .{ .message = "cannot read an uninitialized value" },
    });
}

test "compositional record transfer evaluates a moved field once before publishing its siblings" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\Box := (.amount: Int32, .p: &Int32)
        \\make := (.n: Int32, .p: &Int32) -> (.w: Box) { w = (.amount = n, .p = p) }
        \\read := (.box: Box) -> (.r: Int32) { r = box.amount + box.p& }
        \\main := () -> (.status_code: Int32) {
        \\    a :: Int32 = 12
        \\    b :: Int32 = 30
    ;
    const named = prefix ++ "\n    box: Box = (.amount = ~a, .p = &b)\n    status_code = read(box)";
    const inline_result = prefix ++ "\n    status_code = read(make(~a, &b))";
    inline for (.{ named, inline_result }, 0..) |program, index| {
        try std.testing.expectEqual(@as(i128, 42), try environment.execute(.{
            .name = std.fmt.comptimePrint("moved_field_{d}", .{index}),
            .files = &.{.{ .path = "main.rg", .code = program ++ "\n}" }},
        }, .{}));
        _ = try environment.check(.{
            .name = std.fmt.comptimePrint("moved_field_reused_{d}", .{index}),
            .files = &.{.{ .path = "main.rg", .code = program ++ " + a\n}" }},
            .diagnostic = .{ .message = "cannot read an uninitialized value", .marker = "a\n}" },
        });
    }
}

test "compositional nested calls preserve argument order and the version observed before a move" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\take := (.a: $&Int32, .b: $&Int32) -> (.n: Int32) {
        \\    relocate(.source = a, .destination = b)
        \\    n = 0
        \\}
        \\forward := (.p: &Int32) -> (.result: &Int32) { result = p }
        \\first := (.x: Int32, .y: Int32) -> (.r: Int32) { r = x }
        \\read := (.p: &Int32, .unused: Int32) -> (.r: Int32) { r = p& }
        \\main := () -> (.status_code: Int32) {
        \\    a :: Int32 = 42
        \\    b :: Int32
        \\    saved := &a
    ;
    const call = "take($&a, $&b)";
    const start = prefix ++ "\n    status_code = ";
    try std.testing.expectEqual(@as(i128, 42), try environment.execute(.{
        .name = "loaded_before_move",
        .files = &.{.{ .path = "main.rg", .code = start ++ "first(saved&, " ++ call ++ ")\n}" }},
    }, .{}));
    try std.testing.expectEqual(@as(i128, 0), try environment.execute(.{
        .name = "move_once_then_load",
        .files = &.{.{ .path = "main.rg", .code = start ++ "first(" ++ call ++ ", forward(&b)&)\n}" }},
    }, .{}));
    inline for (.{ "first(" ++ call ++ ", saved&)", "read(&a, " ++ call ++ ")", "read(forward(&a), " ++ call ++ ")" }, 0..) |expression, i| {
        _ = try environment.check(.{
            .name = std.fmt.comptimePrint("stale_argument_{d}", .{i}),
            .files = &.{.{ .path = "main.rg", .code = start ++ expression ++ "\n}" }},
            .diagnostic = .{ .message = "reference observes an expired storage generation" },
        });
    }
    _ = try environment.check(.{
        .name = "uninitialized_before_move",
        .files = &.{.{ .path = "main.rg", .code = start ++ "first(b, " ++ call ++ ")\n}" }},
        .diagnostic = .{ .message = "cannot read an uninitialized value" },
    });
}

test "compositional indexing evaluates a receiver before the index and reads its place afterwards" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\values := () -> (.data: (.items: [2]Int32)) { data = (.items = (20, 42)) }
        \\index := (.a: $&[2]Int32, .b: $&[2]Int32) -> (.i: UIntNative) {
        \\    relocate(.source = a, .destination = b)
        \\    i = 1
        \\}
        \\main := () -> (.status_code: Int32) {
        \\    a :: [2]Int32 = (20, 42)
        \\    b :: [2]Int32
        \\    saved ::= &a
    ;
    const start = prefix ++ "\n    status_code = ";
    const end = "[index($&a, $&b)]\n}";
    inline for (.{ "b", "values().items" }, 0..) |receiver, i| {
        try std.testing.expectEqual(@as(i128, 42), try environment.execute(.{
            .name = std.fmt.comptimePrint("index_after_move_{d}", .{i}),
            .files = &.{.{ .path = "main.rg", .code = start ++ receiver ++ end }},
        }, .{}));
    }
    _ = try environment.check(.{
        .name = "index_vacated_array",
        .files = &.{.{ .path = "main.rg", .code = start ++ "a" ++ end }},
        .diagnostic = .{ .message = "cannot read an uninitialized value" },
    });
    _ = try environment.check(.{
        .name = "index_expired_array",
        .files = &.{.{ .path = "main.rg", .code = start ++ "saved&" ++ end }},
        .diagnostic = .{ .message = "reference observes an expired storage generation" },
    });
}

test "compositional nested calls preserve only argument checks reached before divergence" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\stop := (.unused: Int32) -> (.r: Int32) { while true {} }
        \\first := (.x: Int32, .y: Int32) -> (.r: Int32) { r = x }
        \\main := () -> (.status_code: Int32) {
        \\    vacant :: Int32
    ;
    _ = try environment.check(.{
        .name = "argument_after_divergence",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n    status_code = first(stop(0), vacant)\n}" }},
    });
    inline for (.{ "first(vacant, stop(0))", "first(0, stop(vacant))" }, 0..) |call, i| {
        _ = try environment.check(.{
            .name = std.fmt.comptimePrint("argument_before_divergence_{d}", .{i}),
            .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n    status_code = " ++ call ++ "\n}" }},
            .diagnostic = .{ .message = "cannot read an uninitialized value" },
        });
    }
}

test "production compositional safety captures the backing of a projected read" {
    const allocator = std.testing.allocator;
    var environment = try Environment.init(allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\Cell := (.number: Int32)
        \\Handle := (.reference: &Cell)
        \\select_handle := (.left: &Cell, .right: &Cell, .flag: Bool) -> (.result: Handle) {
        \\    if flag { result = (.reference = left) } else { result = (.reference = right) }
        \\}
        \\read_field := (.cell: &Cell) -> (.result: Int32) {
        \\    field := &cell&.number
        \\    result = field&
        \\}
        \\probe := (.flag: Bool) -> (.result: Int32) {
        \\    left: Cell = (.number = 42)
        \\    right :: Cell = (.number = 7)
        \\    selected :: Handle = select_handle(&left, &right, flag)
        \\    field := &selected.reference&.number
    ;
    const entry = "\n}\nmain := () -> (.status_code: Int32) { status_code = probe(false) }\n";
    try std.testing.expectEqual(@as(i128, 7), try environment.execute(.{
        .name = "read_projected_symbolic_storage",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n    result = field&" ++ entry }},
    }, .{}));
    try std.testing.expectEqual(@as(i128, 7), try environment.execute(.{
        .name = "read_projected_storage_after_reference_retarget",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n    selected.reference = &left\n    result = field&" ++ entry }},
    }, .{}));
    try std.testing.expectEqual(@as(i128, 42), try environment.execute(.{
        .name = "read_projected_formal_storage",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n    result = read_field(&left)" ++ entry }},
    }, .{}));
    _ = try environment.check(.{
        .name = "read_projected_expired_storage",
        .files = &.{.{ .path = "main.rg", .code = prefix ++
            "\n    selected.reference = &left\n    destination :: Cell\n    relocate(.source = $&right, .destination = $&destination)" ++
            "\n    result = field&" ++ entry }},
        .diagnostic = .{ .message = "reference observes an expired storage generation" },
    });
}

test "production compositional safety composes a nested reference erasure" {
    const allocator = std.testing.allocator;
    var environment = try Environment.init(allocator, std.testing.io);
    defer environment.deinit();

    _ = try environment.check(.{
        .name = "nested_reference_erasure",
        .files = &.{.{ .path = "main.rg", .code =
        \\keep := (.base: &Any) -> (.result: &Any) {
        \\    result = base
        \\}
        \\test_nested_erase_forward := (.base: &UIntNative) -> (.result: &Any) {
        \\    result = keep(.base = erase_reference#(UIntNative)(.base = base).reference).result
        \\}
        \\main := () -> () {
        \\    number: UIntNative = 1
        \\    result := test_nested_erase_forward(.base = &number).result
        \\}
        }},
        .check_graph = struct {
            fn check(graph: *const @import("global/graph.zig").GlobalSemanticGraph) !void {
                var publisher = FunctionEffects.Publisher.init(std.testing.allocator, graph);
                defer publisher.deinit();
                for (graph.functions.items, 0..) |function, index| {
                    const name = graph.text(graph.declarationSourceName(function.declaration));
                    if (!std.mem.eql(u8, name, "test_nested_erase_forward")) continue;
                    const summary = try publisher.inferFlow(@enumFromInt(index));
                    const input = graph.binding_refs.items[function.input_bindings.start];
                    try std.testing.expect(summary.provesExactReference(summary.results[0], input));
                    for (summary.inputs) |port| try std.testing.expect(port.property.kind != .reference_origin);
                    const source = summary.exactReferenceSource(summary.results[0]) orelse return error.MissingEffectInput;
                    try std.testing.expectEqual(.generation, source.property.kind);
                    return;
                }
                return error.MissingForwarder;
            }
        }.check,
    });
}

test "compositional contract access bounds hold under static selection and erasure" {
    const allocator = std.testing.allocator;
    var environment = try Environment.init(allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\Cell := (.value: Int32)
        \\load := (.input: &Int32) -> (.n: Int32) { n = input& }
        \\Reader#(.T: Type): Contract = (
        \\    .sample: (.self: &T, .input: &Int32) -> (.n: Int32) where {
    ;
    const body =
        \\    }
        \\)
        \\implement Reader#(Cell) (
        \\    .sample = (.self: &Cell, .input: &Int32) -> (.n: Int32) { n = load(input) }
        \\)
        \\main := () -> () {
        \\    cell ::= Cell(1)
        \\    x :: Int32 = 44
    ;
    inline for (.{ false, true }) |erased| {
        const call = if (erased)
            \\    reader ::= Virtual#(Reader)(&cell)
            \\    if Reader#().sample(&reader, &x) != 44 { abort }
        else
            \\    if Reader#(Cell).sample(&cell, &x) != 44 { abort }
        ;
        inline for (.{ false, true }) |allowed| {
            const bound = if (allowed) "reads(input)" else "no_access()";
            _ = try environment.check(.{
                .name = (if (erased) "erased_" else "direct_") ++ (if (allowed) "allowed_read" else "hidden_read"),
                .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n" ++ bound ++ "\n" ++ body ++ "\n" ++ call ++ "\n}" }},
                .diagnostic = if (allowed) null else .{ .message = "cannot prove its declared access bounds" },
            });
        }
    }
}

test "compositional contract permits a plain store only through the declared writer" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\Cell := (.value: $&Int32, .other: $&Int32)
        \\Setter#(.T: Type): Contract = (
        \\    .set: (.self: &T) -> () where { reads(self)
    ;
    const suffix =
        \\    }
        \\)
        \\implement Setter#(Cell) (
        \\    .set = (.self: &Cell) -> () { self&.value& = 42 }
        \\)
        \\main := () -> () {
        \\    x :: Int32 = 1
        \\    cell ::= Cell($&x, $&x)
        \\    Setter#(Cell).set(&cell)
        \\}
    ;
    inline for (.{ "writes(self.value)", "reads(self.value)", "writes(self.other)" }, 0..) |bound, i| {
        _ = try environment.check(.{
            .name = std.fmt.comptimePrint("store_bound_{d}", .{i}),
            .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n" ++ bound ++ "\n" ++ suffix }},
            .diagnostic = if (i == 0) null else .{ .marker = "implement Setter#(Cell)", .message = "cannot prove its declared access bounds" },
        });
    }
}

test "compositional contract separates the mapped access from the retained release observation" {
    const allocator = std.testing.allocator;
    var environment = try Environment.init(allocator, std.testing.io);
    defer environment.deinit();

    const prefix =
        \\Source := (.spare: $&Memory, .memory: $&Memory)
        \\Reserve#(.T: Type): Contract = (
    ;
    const method =
        \\    .reserve: (.self: $&T, .gate: &Int32) -> (.result: Errable#(Allocation, (..out_of_memory))) where {
        \\        reads(gate)
    ;
    const implementation =
        \\        on result ..error {}
        \\    }
        \\)
        \\implement Reserve#(Source) (
    ;
    const body =
        \\    .reserve = (.self: $&Source, .gate: &Int32) -> (.result: Errable#(Allocation, (..out_of_memory))) {
        \\        if gate& == 0 { result = ..error(.reason = ..out_of_memory) return }
        \\        result = map_pages(self&.memory, .size = 1, .alignment = 1)
        \\    }
        \\)
        \\main := () -> () {
        \\    ffi ::= ForeignFunctionInterface()
        \\    m ::= Memory(.ffi = $&ffi)
        \\    source ::= Source($&m, $&m)
        \\    gate :: Int32 = 1
        \\    a ::= Reserve#(Source).reserve(.self = $&source, .gate = &gate)
        \\    match a {
        \\        ..error _ { abort }
        \\        ..ok ~owner {
    ;
    const end =
        \\            deinit(.self = $&owner)
        \\        }
        \\    }
        \\}
    ;
    const Check = enum { valid, sibling, dependency, expired };
    inline for (.{ false, true }) |mapped| {
        inline for (comptime std.meta.tags(Check)) |check| {
            const field = if (check == .sibling) "spare" else "memory";
            const role = if (mapped) ".backing: Region#(T)" else "";
            const access = if (mapped) "reads(self.backing)" else "reads(self) reads(self." ++ field ++ ")";
            const mapping = if (mapped) ".backing = region(self." ++ field ++ ")" else "";
            const dependency = if (check == .dependency) "gate" else if (mapped) "self.backing" else "self";
            const success = "on result ..ok { owns(result) depends_on(result, " ++ dependency ++ ") }";
            const move = if (check == .expired)
                \\            moved :: ForeignFunctionInterface
                \\            relocate(.source = $&ffi, .destination = $&moved)
            else
                \\            moved :: Int32
                \\            relocate(.source = $&gate, .destination = $&moved)
            ;
            const code = prefix ++ "\n" ++ role ++ "\n" ++ method ++ "\n" ++ access ++ "\n" ++ success ++ "\n" ++
                implementation ++ "\n" ++ mapping ++ "\n" ++ body ++ "\n" ++ move ++ "\n" ++ end;
            // The caller aliases both fields. The implementation must still
            // prove the declared target for all providers of this shape.
            _ = try environment.check(.{
                .name = (if (mapped) "mapped_" else "direct_") ++ @tagName(check),
                .files = &.{.{ .path = "main.rg", .code = code }},
                .diagnostic = switch (check) {
                    .valid => null,
                    .sibling => .{ .marker = "implement Reserve#(Source)", .message = "cannot prove its declared access bounds" },
                    .dependency => .{ .marker = "implement Reserve#(Source)", .message = "returns an undeclared output dependency" },
                    .expired => .{ .origin = .bundled_core, .marker = "_release_c_storage(.address = data.address", .message = "reference observes an expired storage generation" },
                },
            });
        }
    }
}

test "compositional Virtual distinguishes mapped result sources from entry checks" {
    const allocator = std.testing.allocator;
    var environment = try Environment.init(allocator, std.testing.io);
    defer environment.deinit();

    const prefix =
        \\Role := (.item: &Int32, .gate: &Int32)
        \\Answer: Type = (..some &Int32, ..none)
        \\model := (.self: &Role) -> (.result: Answer) {
        \\    if self&.gate& > 0 { result = ..some self&.item } else { result = ..none }
        \\}
        \\Lookup#(.T: Type): Contract = (
        \\    .source: Region#(T)
    ;
    const method =
        \\    .lookup: (.self: &T) -> (.result: Answer) where {
        \\        effects_like(model)
    ;
    const implementation =
        \\        on result ..none {}
        \\    }
        \\)
        \\Present := (.key: &Int32, .tag: Int32, .reference: &Int32)
        \\implement Lookup#(Present) (
        \\    .item = capture(self.reference)
        \\    .gate = capture(self.key)
    ;
    const body =
        \\    .lookup = (.self: &Present) -> (.result: Answer) {
        \\        if self&.key& > 0 { result = ..some self&.reference } else { result = ..none }
        \\    }
        \\)
        \\run := (.item: &Int32, .key: &Int32) -> () {
        \\    provider ::= Present(key, 1, item)
        \\    handle ::= Virtual#(Lookup)(&provider)
        \\    _ = lookup(&handle)
        \\}
        \\main := () -> () {
        \\    value :: Int32 = 7
        \\    gate :: Int32 = 1
    ;
    // Separation depends on the caller's substitution. Capturing the
    // same input twice is legal only within one named domain.
    const Check = enum { valid, wrong_source, missing_check, alias, grouped };
    inline for (comptime std.meta.tags(Check)) |case| {
        const permit = if (case == .grouped) "" else ".permit: Region#(T)\n";
        const access = switch (case) {
            .missing_check => "reads(self.permit) reads(self.source)\n",
            .grouped => "",
            else => "reads(self.permit)\n",
        };
        const role = if (case == .wrong_source) "permit" else "source";
        const mapping = if (case == .grouped)
            ".source = region(self.reference, self.key)"
        else
            ".source = region(self.reference)\n.permit = region(self.key)";
        const key = if (case == .alias or case == .grouped) "value" else "gate";
        const code = prefix ++ "\n" ++ permit ++ method ++ "\n" ++ access ++ "on result ..some { depends_on(result, self." ++ role ++ ") }\n" ++
            implementation ++ "\n" ++ mapping ++ "\n" ++ body ++ "\nrun(&value, &" ++ key ++ ")\n}";
        _ = try environment.check(.{
            .name = "mapped_virtual_" ++ @tagName(case),
            .files = &.{.{ .path = "main.rg", .code = code }},
            .diagnostic = switch (case) {
                .valid, .grouped => null,
                .alias => .{ .marker = "Virtual#(Lookup)", .message = "storage domains share a storage generation" },
                .wrong_source => .{ .marker = "Virtual#(Lookup)", .message = "returns a dependency outside the declared output contract" },
                .missing_check => .{ .marker = "Virtual#(Lookup)", .message = "checks the declared region on entry for every outcome" },
            },
        });
    }
}

test "compositional contract proves consumption on the selected body including alias reflections" {
    const allocator = std.testing.allocator;
    var environment = try Environment.init(allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\Resource := (.n: Int32)
        \\implement Deinit#(Resource) (.deinit = (.self: $&Resource) -> () {})
        \\Releaser#(.T: Type): Contract = (
        \\    .release: (.self: &T, .item: $&Resource) -> () where consumes(item)
        \\)
        \\Manager := (.n: Int32)
        \\implement Releaser#(Manager) (
        \\    .release = (.self: &Manager, .item: $&Resource) -> () {
    ;
    const suffix =
        \\    }
        \\)
        \\main := () -> () {
        \\    m ::= Manager(0)
        \\    resource ::= Resource(0)
        \\    Releaser#(Manager).release(&m, $&resource)
        \\}
    ;
    inline for (.{ false, true }) |destroys| {
        const action = if (destroys) "deinit(.self = item)" else "";
        _ = try environment.check(.{
            .name = if (destroys) "selected_consumption" else "missing_consumption",
            .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n" ++ action ++ "\n" ++ suffix }},
            .diagnostic = if (destroys) null else .{ .message = "cannot prove consumes" },
        });
    }
}

test "production compositional safety checks storage preservation before Virtual erasure" {
    const allocator = std.testing.allocator;
    var environment = try Environment.init(allocator, std.testing.io);
    defer environment.deinit();
    _ = try environment.check(.{
        .name = "virtual_void_replaces_input",
        .files = &.{.{ .path = "main.rg", .code =
        \\Editor#(.T: Type): Contract = (
        \\    .edit: (.self: &T, .target: $&Int32) -> () where {}
        \\)
        \\Cell := (.number: Int32)
        \\replace := (.target: $&Int32) -> () { target&= 42 }
        \\implement Editor#(Cell) (
        \\    .edit = (.self: &Cell, .target: $&Int32) -> () { replace(.target = target) }
        \\)
        \\main := () -> () {
        \\    cell: Cell = (.number = 1)
        \\    editor := Virtual#(Editor)(&cell)
        \\}
        }},
        .diagnostic = .{ .message = "Virtual implementation does not preserve input storage as required by the contract" },
    });
}

test "production compositional safety checks erased arguments through owner cleanup" {
    const allocator = std.testing.allocator;
    var environment = try Environment.init(allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\Sink#(.T: Type): Contract = (
        \\    .put: (.self: $&T, .item: &Int32, .offset: Int32) -> () where {}
        \\)
        \\Cell := (.number: Int32)
        \\implement Sink#(Cell) (
        \\    .put = (.self: $&Cell, .item: &Int32, .offset: Int32) -> () {
        \\        self&.number = item& + offset
        \\    }
        \\)
        \\Owner := (.sink: Virtual#(Sink), .item: &Int32, .offset: Int32)
        \\implement Deinit#(Owner) (
        \\    .deinit = (.self: $&Owner) -> () {
        \\        put($&self&.sink, self&.item, self&.offset)
        \\    }
        \\)
        \\main := () -> () {
        \\    cell :: Cell = (.number = 1)
        \\    sink := Virtual#(Sink)($&cell)
        \\    item :: Int32 = 42
        \\    owner: Owner = (.sink = sink, .item = &item, .offset = 1)
        \\    moved ::= ~owner
    ;
    inline for (.{ false, true }) |expired| {
        _ = try environment.check(.{
            .name = if (expired) "erased_stale_argument" else "erased_live_argument",
            .files = &.{.{ .path = "main.rg", .code = prefix ++ (if (expired) "\n    target :: Int32\n    relocate(.source = $&item, .destination = $&target)" else "") ++ "\n}" }},
            .diagnostic = if (expired) .{ .message = "reference observes an expired storage generation" } else null,
        });
    }
}

test "compositional Virtual dispatch requirements follow reached calls even before abort" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    // The provider is checked at construction. The saved observation is
    // required only on the path reaching the dispatch, even before abort.
    const program =
        \\Reader#(.T: Type): Contract = (
        \\    .read: (.self: &T) -> (.result: Int32) where {}
        \\)
        \\Cell := (.number: Int32)
        \\implement Reader#(Cell) (
        \\    .read = (.self: &Cell) -> (.result: Int32) { result = self&.number }
        \\)
        \\use := (.reader: &Virtual#(Reader)) -> () { ignored ::= read(reader) }
        \\maybe := (.reader: &Virtual#(Reader), .run: Bool) -> () {
        \\    if run {
        \\        use(reader)
        \\        abort
        \\    }
        \\}
        \\main := () -> () {
        \\    cell :: Cell = (.number = 1)
        \\    captured := Virtual#(Reader)(&cell)
        \\    target :: Cell
        \\    relocate(.source = $&cell, .destination = $&target)
        \\    maybe(.reader = &captured, .run =
    ;
    _ = try environment.check(.{
        .name = "unreached_erased_requirement",
        .files = &.{.{ .path = "main.rg", .code = program ++ " false)\n}" }},
    });
    _ = try environment.check(.{
        .name = "reached_erased_requirement",
        .files = &.{.{ .path = "main.rg", .code = program ++ " true)\n}" }},
        .diagnostic = .{ .message = "reference observes an expired storage generation" },
    });
}

test "compositional Virtual access follows the captured receiver across distinct implementations" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\Reader#(.T: Type): Contract = (
        \\    .read: (.self: &T) -> (.result: Int32) where {}
        \\)
        \\Cell := (.number: Int32)
        \\implement Reader#(Cell) (
        \\    .read = (.self: &Cell) -> (.result: Int32) { result = self&.number }
        \\)
        \\use := (.reader: &Virtual#(Reader)) -> (.result: Int32) { result = read(reader) }
        \\copy := (.reader: Virtual#(Reader)) -> (.result: Int32) { result = read(&reader) }
    ;
    const direct = prefix ++ "\n" ++
        \\Other := (.unused: UIntNative, .value: Int32)
        \\implement Reader#(Other) (
        \\    .read = (.self: &Other) -> (.result: Int32) { result = self&.value }
        \\)
        \\main := () -> (.status_code: Int32) {
        \\    cell :: Cell = (.number = 42)
        \\    other :: Other = (.unused = 0, .value = 7)
        \\    a := Virtual#(Reader)(&cell)
        \\    b := Virtual#(Reader)(&other)
    ;
    try std.testing.expectEqual(@as(i128, 42), try environment.execute(.{
        .name = "multiple_readers",
        .files = &.{.{ .path = "main.rg", .code = direct ++ "\n" ++
            \\    if use(&b) != 7 { abort }
            \\    if copy(a) != 42 { abort }
            \\    if copy(b) != 7 { abort }
            \\    status_code = use(&a)
            \\}
        }},
    }, .{}));
    inline for (.{ "use(&b)", "copy(b)" }) |call| {
        _ = try environment.check(.{
            .name = "stale_reader",
            .files = &.{.{ .path = "main.rg", .code = direct ++
                "\n    target :: Other\n    relocate(.source = $&other, .destination = $&target)\n    status_code = " ++ call ++ "\n}" }},
            .diagnostic = .{ .message = "reference observes an expired storage generation" },
        });
    }
    // Erasing the receiver must not erase a separate execution
    // requirement, even when the implementation preserves every input.
    inline for (.{ "result = counter", "counter = 7\n        result = 7" }, 0..) |body, index| {
        _ = try environment.check(.{
            .name = std.fmt.comptimePrint("hidden_module_access_{d}", .{index}),
            .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n" ++
                \\counter :: Int32 = 0
                \\Other := (.unused: UIntNative)
                \\implement Reader#(Other) (
                \\    .read = (.self: &Other) -> (.result: Int32) {
            ++ "\n        " ++ body ++ "\n" ++
                \\    }
                \\)
                \\main := () -> (.status_code: Int32) {
                \\    cell ::= Cell(42)
                \\    a := Virtual#(Reader)(&cell)
                \\    other ::= Other(0)
                \\    b := Virtual#(Reader)(&other)
                \\    if use(&a) != 42 { abort }
                \\    status_code = use(&b)
                \\}
            }},
            .diagnostic = .{ .message = "the hidden requirements of this Virtual implementation", .marker = "Virtual#(Reader)(&other)" },
        });
    }
    _ = try environment.check(.{
        .name = "hidden_reader_access",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n" ++
            \\Hidden := (.value: &Int32)
            \\implement Reader#(Hidden) (
            \\    .read = (.self: &Hidden) -> (.result: Int32) { result = self&.value& }
            \\)
            \\main := () -> (.status_code: Int32) {
            \\    cell ::= Cell(42)
            \\    a := Virtual#(Reader)(&cell)
            \\    number :: Int32 = 7
            \\    hidden ::= Hidden(&number)
            \\    b := Virtual#(Reader)(&hidden)
            \\    if use(&a) != 42 { abort }
            \\    status_code = use(&b)
            \\}
        }},
        .diagnostic = .{ .message = "the hidden requirements of this Virtual implementation", .marker = "Virtual#(Reader)(&hidden)" },
    });
}

test "production compositional safety checks erased receiver requirements at dispatch" {
    const allocator = std.testing.allocator;
    var environment = try Environment.init(allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\Reader#(.T: Type): Contract = (
        \\    .read: (.self: &T) -> (.result: Int32) where {}
        \\)
        \\Box := (.reader: Virtual#(Reader))
        \\use := (.box: &Box) -> (.result: Int32) { result = read(&box&.reader) }
    ;
    const direct = prefix ++ "\n" ++
        \\Cell := (.number: Int32)
        \\implement Reader#(Cell) (
        \\    .read = (.self: &Cell) -> (.result: Int32) { result = self&.number }
        \\)
        \\main := () -> (.status_code: Int32) {
        \\    cell :: Cell = (.number = 42)
        \\    reader := Virtual#(Reader)(&cell)
        \\    box: Box = (.reader = reader)
    ;
    try std.testing.expectEqual(@as(i128, 42), try environment.execute(.{
        .name = "erased_live",
        .files = &.{.{ .path = "main.rg", .code = direct ++ "\n    status_code = use(&box)\n}" }},
    }, .{}));
    _ = try environment.check(.{
        .name = "erased_stale",
        .files = &.{.{ .path = "main.rg", .code = direct ++ "\n    target :: Cell\n    relocate(.source = $&cell, .destination = $&target)\n    status_code = use(&box)\n}" }},
        .diagnostic = .{ .message = "reference observes an expired storage generation" },
    });
    const cleanup = prefix ++ "\n" ++
        \\Owner := (.reader: Virtual#(Reader))
        \\implement Deinit#(Owner) (
        \\    .deinit = (.self: $&Owner) -> () { value := read(&self&.reader) }
        \\)
        \\Cell := (.number: Int32)
        \\implement Reader#(Cell) (
        \\    .read = (.self: &Cell) -> (.result: Int32) { result = self&.number }
        \\)
        \\main := () -> () {
        \\    cell :: Cell = (.number = 42)
        \\    reader := Virtual#(Reader)(&cell)
        \\    owner: Owner = (.reader = reader)
        \\    moved ::= ~owner
    ;
    inline for (.{ false, true }) |expired| {
        _ = try environment.check(.{
            .name = if (expired) "erased_stale_cleanup" else "erased_live_cleanup",
            .files = &.{.{ .path = "main.rg", .code = cleanup ++ (if (expired) "\n    target :: Cell\n    relocate(.source = $&cell, .destination = $&target)" else "") ++ "\n}" }},
            .diagnostic = if (expired) .{ .message = "reference observes an expired storage generation" } else null,
        });
    }
    _ = try environment.check(.{
        .name = "erased_hidden_requirement",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n" ++
            \\Cell := (.number: &Int32)
            \\implement Reader#(Cell) (
            \\    .read = (.self: &Cell) -> (.result: Int32) { result = self&.number& }
            \\)
            \\main := () -> (.status_code: Int32) {
            \\    number :: Int32 = 42
            \\    cell: Cell = (.number = &number)
            \\    reader := Virtual#(Reader)(&cell)
            \\    box: Box = (.reader = reader)
            \\    status_code = use(&box)
            \\}
        }},
        .diagnostic = .{ .message = "compositional safety does not yet support the hidden requirements of this Virtual implementation" },
    });
}

test "production compositional safety checks dependencies inside a Virtual receiver" {
    const allocator = std.testing.allocator;
    var environment = try Environment.init(allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\ReadRole := (.source: &Int32)
        \\read_effect := (.self: &ReadRole) -> (.result: Int32) { result = self&.source& }
        \\Reader#(.T: Type): Contract = (
        \\    .read: (.self: &T) -> (.result: Int32) where effects_like(read_effect)
        \\)
        \\Cell := (.number: &Int32)
        \\implement Reader#(Cell) (
        \\    .read = (.self: &Cell) -> (.result: Int32) { result = self&.number& }
        \\)
        \\main := () -> (.status_code: Int32) {
        \\    number :: Int32 = 42
        \\    cell :: Cell = (.number = &number)
        \\    reader := Virtual#(Reader)(&cell)
        \\    copy := reader
    ;
    const two_cells = prefix ++
        \\
        \\    other_number :: Int32 = 23
        \\    other :: Cell = (.number = &other_number)
        \\    other_reader := Virtual#(Reader)(&other)
    ;
    try std.testing.expectEqual(@as(i128, 7), try environment.execute(.{
        .name = "virtual_retargeted_field",
        .files = &.{.{ .path = "main.rg", .code = two_cells ++ "\n" ++
            \\    replacement: Int32 = 7
            \\    cell.number = &replacement
            \\    if read(&other_reader) != 23 { abort }
            \\    target :: Int32
            \\    relocate(.source = $&number, .destination = $&target)
            \\    status_code = read(&copy)
            \\}
        }},
    }, .{}));
    inline for (.{ prefix, two_cells }, 0..) |handles, index| {
        inline for (.{ false, true }) |expired| {
            _ = try environment.check(.{
                .name = std.fmt.comptimePrint("virtual_receiver_{d}_expired_{}", .{ index, expired }),
                .files = &.{.{ .path = "main.rg", .code = handles ++ (if (expired) "\n    target :: Int32\n    relocate(.source = $&number, .destination = $&target)" else "") ++ "\n    status_code = read(&copy)\n}" }},
                .diagnostic = if (expired) .{ .message = "reference observes an expired storage generation" } else null,
            });
        }
    }
}

test "production compositional safety binds known Virtual receiver effects" {
    const allocator = std.testing.allocator;
    var environment = try Environment.init(allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\Editor#(.T: Type): Contract = (
        \\    .read: (.self: &T) -> (.result: Int32) where {}
        \\    .write: (.self: $&T, .number: Int32) -> () where {}
        \\)
        \\Cell := (.number: Int32)
        \\implement Editor#(Cell) (
        \\    .read = (.self: &Cell) -> (.result: Int32) { result = self&.number }
        \\    .write = (.self: $&Cell, .number: Int32) -> () { self&.number = number }
        \\)
    ;
    _ = try environment.check(.{
        .name = "known_virtual_receiver",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n" ++
            \\main := () -> (.status_code: Int32) {
            \\    cell :: Cell = (.number = 1)
            \\    editor ::= Virtual#(Editor)($&cell)
            \\    write($&editor, 0)
            \\    copy :: Virtual#(Editor) = editor
            \\    second := copy
            \\    status_code = read(&second)
            \\}
        }},
    });
    inline for (.{ false, true }) |expired| {
        _ = try environment.check(.{
            .name = if (expired) "virtual_forward_expired" else "virtual_receiver_through_calls",
            .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n" ++
                \\forward := (.handle: Virtual#(Editor)) -> (.result: Virtual#(Editor)) {
                \\    copy := handle
                \\    result = copy
                \\}
                \\main := () -> () {
                \\    cell :: Cell = (.number = 1)
                \\    editor := Virtual#(Editor)($&cell)
                \\    first := forward(.handle = editor).result
                \\    second := forward(.handle = first).result
            ++ (if (expired) "\n    target :: Cell\n    relocate(.source = $&cell, .destination = $&target)" else "") ++ "\n" ++
                \\    result := read(&second)
                \\}
            }},
            .diagnostic = if (expired) .{ .message = "reference observes an expired storage generation" } else null,
        });
    }
    inline for (.{ true, false }) |left| inline for (.{ true, false }) |write| {
        _ = try environment.check(.{
            .name = if (write) (if (left) "virtual_write_left" else "virtual_write_right") else if (left) "virtual_selected_live" else "virtual_selected_vacant",
            .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n" ++ (
                \\choose := (.a: $&Cell, .b: $&Cell, .left: Bool) -> (.result: $&Cell) {
                \\    if left { result = a } else { result = b }
                \\}
                \\main := () -> (.status_code: Int32) {
                \\    a :: Cell = (.number = 0)
                \\    b :: Cell
                \\    selected ::= choose(.a = $&a, .b = $&b, .left =
            ) ++ (if (left) "true" else "false") ++
                \\    ).result
                \\    editor ::= Virtual#(Editor)(selected)
            ++ (if (write) "\n    write($&editor, 0)\n    status_code = 0\n}" else "\n    status_code = read(&editor)\n}") }},
            .diagnostic = if (left) null else .{ .message = if (write) "cannot write a field or element of an uninitialized value" else "cannot read an uninitialized value" },
        });
    };
    _ = try environment.check(.{
        .name = "known_virtual_receiver_is_uninitialized",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n" ++
            \\main := () -> (.status_code: Int32) {
            \\    cell :: Cell
            \\    editor := Virtual#(Editor)($&cell)
            \\    copy :: Virtual#(Editor) = editor
            \\    second := copy
            \\    status_code = read(&second)
            \\}
        }},
        .diagnostic = .{ .message = "cannot read an uninitialized value" },
    });
}

test "compositional propagation selects one owner and drops it exactly once" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\Guard := (.counter: $&Int32)
        \\implement Deinit#(Guard) (.deinit = (.self: $&Guard) -> () { self&.counter& = self&.counter& + 100 })
        \\attempt := (.fail: Bool, .count: $&Int32) -> (.result: Errable#(Guard, (..denied))) {
        \\    count& = count& + 1
        \\    if fail {
        \\        result = ..error(.reason = ..denied)
        \\        return
        \\    }
        \\    result = ..ok(.counter = count)
        \\}
        \\forward := (.fail: Bool, .count: $&Int32) -> (.result: Errable#(Guard, (..denied, ..other))) {
        \\    guard ::= attempt(.fail = fail, .count = count)!
        \\    count& = count& + 10
    ;
    const suffix =
        \\    result = ..ok ~guard
        \\}
        \\main := () -> (.status_code: Int32) {
        \\    count :: Int32 = 0
        \\    first ::= forward(.fail = true, .count = $&count)
        \\    match first { ..error _ {} ..ok ~bad { abort } }
        \\    {
        \\        second ::= forward(.fail = false, .count = $&count)
        \\        match second { ..error _ { abort } ..ok ~guard {} }
        \\    }
        \\    status_code = count
        \\}
    ;
    try std.testing.expectEqual(@as(i128, 112), try environment.execute(.{
        .name = "propagate_owner",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n" ++ suffix }},
    }, .{}));
    _ = try environment.check(.{
        .name = "propagate_spent_owner",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\ndeinit(.self = $&guard)\n" ++ suffix }},
        .diagnostic = .{ .message = "cannot move a value from an empty slot" },
    });
}

test "compositional propagation preserves the observation at the call site" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\attempt := (.ref: &Int32) -> (.result: Errable#(&Int32, (..denied))) { result = ..ok ref }
        \\forward := (.ref: &Int32) -> (.result: Errable#(&Int32, (..denied))) {
        \\    alias ::= attempt(.ref = ref)!
        \\    result = ..ok alias
        \\}
        \\main := () -> (.status_code: Int32) {
        \\    n :: Int32 = 7
        \\    value ::= forward(&n)
    ;
    const suffix =
        \\    match value { ..error _ { abort } ..ok p { status_code = p& } }
        \\}
    ;
    try std.testing.expectEqual(@as(i128, 7), try environment.execute(.{
        .name = "propagate_reference",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n" ++ suffix }},
    }, .{}));
    _ = try environment.check(.{
        .name = "propagate_expired_reference",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\nto :: Int32\nrelocate($&n, $&to)\n" ++ suffix }},
        .diagnostic = .{ .message = "reference observes an expired storage generation" },
    });
}

test "production compositional safety propagates errors through cleanup and guards the continuation" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\Guard := (.counter: $&Int32)
        \\implement Deinit#(Guard) (.deinit = (.self: $&Guard) -> () { self&.counter& = self&.counter& + 100 })
        \\attempt := (.fail: Bool, .count: $&Int32) -> (.result: Errable#(Void, (..denied))) {
        \\    count& = count& + 1
        \\    if fail {
        \\        result = ..error(.reason = ..denied)
        \\        return
        \\    }
        \\    result = ..ok Void()
        \\}
        \\forward := (.fail: Bool, .count: $&Int32) -> (.result: Errable#(Void, (..denied))) {
        \\    guard :: Guard = (.counter = count)
        \\    attempt(.fail = fail, .count = count)!
    ;
    const both =
        \\    count& = count& + 10
        \\    result = ..ok Void()
        \\}
        \\main := () -> (.status_code: Int32) {
        \\    count :: Int32 = 0
        \\    match forward(.fail = true, .count = $&count) { ..error _ {} ..ok _ { abort } }
        \\    match forward(.fail = false, .count = $&count) { ..error _ { abort } ..ok _ {} }
        \\    status_code = count
        \\}
    ;
    // Two calls, two cleanups and one successful continuation.
    try std.testing.expectEqual(@as(i128, 212), try environment.execute(.{
        .name = "propagate_cleanup",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n" ++ both }},
    }, .{}));
    const repeated = prefix ++ "\n" ++
        \\    deinit(.self = $&guard)
        \\    deinit(.self = $&guard)
        \\    result = ..ok Void()
        \\}
        \\main := () -> (.status_code: Int32) {
        \\    count :: Int32 = 0
    ;
    const suffix = ", .count = $&count) { ..error _ {} ..ok _ {} }\n    status_code = count\n}";
    try std.testing.expectEqual(@as(i128, 101), try environment.execute(.{
        .name = "propagate_skip_destroy",
        .files = &.{.{ .path = "main.rg", .code = repeated ++ "\n    match forward(.fail = true" ++ suffix }},
    }, .{}));
    _ = try environment.check(.{
        .name = "propagate_reachable_double_destroy",
        .files = &.{.{ .path = "main.rg", .code = repeated ++ "\n    match forward(.fail = false" ++ suffix }},
        .diagnostic = .{ .message = "cannot destroy a value in an empty slot" },
    });
}

test "compositional replacement checks the captured destination and renews only its writer" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\drops :: Int32 = 0
        \\Owner := (.number: Int32, .borrow: &Int32)
        \\implement Deinit#(Owner) (.deinit = (.self: $&Owner) -> () {
        \\    drops = drops * 5 + self&.borrow&
        \\})
        \\forward := (.value: Owner) -> (.result: Owner) { result = ~value }
        \\route := (.value: Owner, .other: Owner) -> (.result: Owner) {
        \\    local ::= ~value
        \\    view := $&local
        \\    via := view
        \\
    ;
    const suffix =
        \\
        \\}
        \\consume := (.p: &Int32, .q: &Int32) -> () {
        \\    first: Owner = (.number = 7, .borrow = p)
        \\    second: Owner = (.number = 8, .borrow = q)
        \\    selected := route(.value = ~first, .other = ~second)
        \\    if selected.number != 8 { abort }
        \\}
        \\main := () -> (.status_code: Int32) {
        \\    num: Int32 = 2
        \\    num2: Int32 = 3
        \\    consume(.p = &num, .q = &num2)
        \\    status_code = drops
        \\}
    ;
    // Each cleanup must run once, in order, using its own capture.
    inline for (.{
        "local = ~other\n    result = ~local",
        "[$&local]&= ~other\n    result = ~local",
        "via&= forward(.value = ~other).result\n    result = ~via&",
        "former ::= ~[$&local]&\n    [$&local]&= ~other\n    result = ~local",
    }, 0..) |body, index| {
        try std.testing.expectEqual(@as(i128, 13), try environment.execute(.{
            .name = std.fmt.comptimePrint("selected_replacement_{d}", .{index}),
            .files = &.{.{ .path = "main.rg", .code = prefix ++ body ++ suffix }},
        }, .{}));
    }
    inline for (.{
        .{ "view&= ~other\n    result = ~via&", "~via&" },
        .{ "former ::= ~[$&local]&\n    [$&local]&= ~other\n    result = ~via&", "~via&" },
        .{ "deinit(.self = $&local)\n    via&= ~other\n    result = ~local", "via&=" },
        .{ "via&= forward(.value = ~local).result\n    result = ~other", "via&=" },
        .{ "[$&local]&= forward(.value = ~local).result\n    result = ~other", "&= forward" },
    }, 0..) |case, index| {
        _ = try environment.check(.{
            .name = std.fmt.comptimePrint("expired_replacement_{d}", .{index}),
            .files = &.{.{ .path = "main.rg", .code = prefix ++ case[0] ++ suffix }},
            .diagnostic = .{ .message = "reference observes an expired storage generation", .marker = case[1] },
        });
    }
}

test "production compositional safety preserves preparation order for owner replacement" {
    const allocator = std.testing.allocator;
    var environment = try Environment.init(allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\Owner := (.number: Int32)
        \\implement Deinit#(Owner) (
        \\    .deinit = (.self: $&Owner) -> () { self&.number = self&.number + 1 }
        \\)
        \\make := (.number: Int32) -> (.result: Owner) {
        \\    value: Owner = (.number = number)
        \\    result = ~value
        \\}
        \\forward := (.owner: Owner) -> (.result: Owner) { result = ~owner }
        \\main := () -> (.status_code: Int32 = 0) {
        \\    value :: Owner
        \\    value = make(9)
        \\    index :: Int32 = 0
        \\    while index < 3 {
        \\        value = make(0)
        \\        value = forward(~value)
        \\        index = index + 1
        \\    }
        \\    finished ::= forward(~value)
    ;
    try std.testing.expectEqual(@as(i128, 0), try environment.execute(.{
        .name = "owner_replacement_order",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n}" }},
    }, .{}));
    _ = try environment.check(.{
        .name = "owner_replacement_repeated_move",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n    duplicate ::= forward(~value)\n}" }},
        .diagnostic = .{ .message = "cannot move a value from an empty slot" },
    });
}

test "compositional moves vacate plain subtrees and leave siblings independent" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\Pair := (.first: Int32, .second: Int32)
        \\identity := (.number: Int32) -> (.result: Int32) { result = number }
        \\main := () -> (.status_code: Int32 = 0) {
        \\    value :: Pair = (.first = 21, .second = 2)
        \\
    ;
    const take = "    a ::= identity(~value.first)\n";
    try std.testing.expectEqual(@as(i128, 42), try environment.execute(.{
        .name = "reinitialize_moved_field",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ take ++
            \\    value.first = a
            \\    b ::= identity(~value.second)
            \\    status_code = value.first * b
            \\}
        }},
    }, .{}));
    const empty = "cannot move a value from an empty slot";
    inline for (.{
        .{ take, "b ::= identity(~value.first)", empty, "first)\n}" },
        .{ take, "b ::= identity(value.first)", "cannot read an uninitialized value", "first)\n}" },
        .{ take, "rest ::= ~value", empty, "~value\n}" },
        .{ "    all ::= ~value\n", "a ::= identity(~value.first)", empty, "first)\n}" },
    }, 0..) |case, i| {
        _ = try environment.check(.{
            .name = std.fmt.comptimePrint("vacant_field_{d}", .{i}),
            .files = &.{.{ .path = "main.rg", .code = prefix ++ case[0] ++ "    " ++ case[1] ++ "\n}" }},
            .diagnostic = .{ .message = case[2], .marker = case[3] },
        });
    }
}

test "compositional match consumes a plain binding independently of its discriminant" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\Maybe := (..some Int32, ..none)
        \\take := (.choice: Maybe) -> (.result: Int32) {
        \\    match choice { ..some ~first { result = ~first } ..none { result = 0 } }
        \\
    ;
    const suffix =
        \\}
        \\main := () -> (.status_code: Int32) { status_code = take(.choice = ..some 42) }
    ;
    try std.testing.expectEqual(@as(i128, 42), try environment.execute(.{
        .name = "plain_choice_move",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ suffix }},
    }, .{}));
    inline for (.{
        .{ "match choice { ..some ~again {} ..none {} }", "choice { ..some ~again" },
        .{ "if is(choice, ..some) { abort }", "choice, ..some)" },
        .{ "copy ::= choice", "choice\n}" },
        .{ "item ::= choice..some", "choice..some" },
    }, 0..) |use, i| {
        _ = try environment.check(.{
            .name = std.fmt.comptimePrint("vacant_choice_{d}", .{i}),
            .files = &.{.{ .path = "main.rg", .code = prefix ++ "    " ++ use[0] ++ "\n" ++ suffix }},
            .diagnostic = .{ .message = "cannot read an uninitialized value", .marker = use[1] },
        });
    }
}

test "compositional foreign record results carry initialization without forging provenance" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const use =
        \\_fetch() -> (.block: Buffer): CFunction(.symbol = "get_block") where { no_access() }
        \\main := () -> () {
        \\    ffi ::= ForeignFunctionInterface()
        \\    saved ::= _fetch(.ffi = $&ffi)
        \\    if saved.data[0] != 0 { abort }
        \\}
    ;
    _ = try environment.check(.{
        .name = "foreign_numeric_record",
        .files = &.{.{ .path = "main.rg", .code = "Buffer: CStruct = (.data: [32]UInt8, .source: UIntNative)\n" ++ use }},
    });
    _ = try environment.check(.{
        .name = "foreign_address_record",
        .files = &.{.{ .path = "main.rg", .code = "Buffer: CStruct = (.data: [32]UInt8, .source: RawPointer#(UInt8))\n" ++ use }},
        .diagnostic = .{ .message = "does not yet support this foreign signature or access contract" },
    });
}

test "compositional projected arrays check the containing place through direct and indirect writes" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const header = "Box := (.bytes: [2]UInt8)\nmain := () -> () {\n";
    const access =
        \\    view ::= $&cell
        \\    cell.bytes[0] = 4
        \\    view&.bytes[1] = cell.bytes[0]
        \\    if view&.bytes[1] != 4 { abort }
        \\}
    ;
    _ = try environment.check(.{
        .name = "array_in_a_record",
        .files = &.{.{ .path = "main.rg", .code = header ++ "    cell :: Box = (.bytes = zeroed#([2]UInt8)())\n" ++ access }},
    });
    _ = try environment.check(.{
        .name = "uninitialized_array_in_a_record",
        .files = &.{.{ .path = "main.rg", .code = header ++ "    cell :: Box\n" ++ access }},
        .diagnostic = .{ .message = "cannot write a field or element of an uninitialized value", .marker = "bytes[0] =" },
    });
}

test "compositional plain reinterpretation preserves the whole storage observation" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const header = "main := () -> () {\n    number :: UInt32";
    const view = "\n    view ::= trusted_reinterpret_reference#(.from: UInt32, .to: Float32)(.base = &number)\n";
    const read = "    if view& != 0.0 { abort }\n}";
    _ = try environment.check(.{
        .name = "whole_object_view",
        .files = &.{.{ .path = "main.rg", .code = header ++ " = 0" ++ view ++ read }},
    });
    _ = try environment.check(.{
        .name = "whole_object_uninitialized",
        .files = &.{.{ .path = "main.rg", .code = header ++ view ++ read }},
        .diagnostic = .{ .message = "cannot read an uninitialized value", .marker = "view&" },
    });
    _ = try environment.check(.{
        .name = "whole_object_reused",
        .files = &.{.{ .path = "main.rg", .code = header ++ " = 0" ++ view ++
            "    saved :: UInt32\n    relocate($&number, $&saved)\n    relocate($&saved, $&number)\n" ++ read }},
        .diagnostic = .{ .message = "reference observes an expired storage generation", .marker = "view&" },
    });
    _ = try environment.check(.{
        .name = "whole_object_oversized",
        .files = &.{.{ .path = "main.rg", .code = "main := () -> () {\n    number :: UInt8 = 0\n" ++
            "    view ::= trusted_reinterpret_reference#(.from: UInt8, .to: Float32)(.base = &number)\n" ++ read }},
        .diagnostic = .{ .message = "access through a lifetime dependency without a distinct storage target" },
    });
}

test "production compositional safety composes audited scalar foreign calls" {
    const allocator = std.testing.allocator;
    var environment = try Environment.init(allocator, std.testing.io);
    defer environment.deinit();
    const audited =
        \\_absolute(.value: Int32) -> (.result: Int32): CFunction(.symbol = "abs") where { no_access() }
        \\invoke := (.ffi: $&ForeignFunctionInterface) -> (.result: Int32) {
        \\    assume ffi
        \\    result = _absolute(0)
        \\}
    ;
    _ = try environment.check(.{
        .name = "composed_audited_foreign_call",
        .files = &.{.{ .path = "main.rg", .code = audited ++ "\n" ++
            \\main := () -> (.status_code: Int32) {
            \\    storage ::= ForeignFunctionInterface()
            \\    assume ffi ::= $&storage
            \\    status_code = invoke()
            \\}
        }},
    });
    _ = try environment.check(.{
        .name = "foreign_call_requires_initialized_capability",
        .files = &.{.{ .path = "main.rg", .code = audited ++ "\n" ++
            \\main := () -> (.status_code: Int32) {
            \\    storage :: ForeignFunctionInterface
            \\    status_code = invoke(.ffi = $&storage)
            \\}
        }},
        .diagnostic = .{ .message = "cannot read an uninitialized value" },
    });
    _ = try environment.check(.{
        .name = "foreign_call_requires_access_contract",
        .files = &.{.{ .path = "main.rg", .code =
        \\_absolute(.value: Int32) -> (.result: Int32): CFunction(.symbol = "abs")
        \\main := () -> (.status_code: Int32) {
        \\    storage ::= ForeignFunctionInterface()
        \\    status_code = _absolute(.value = 0, .ffi = $&storage)
        \\}
        }},
        .diagnostic = .{ .message = "does not yet support this foreign signature or access contract" },
    });
}

test "production compositional safety rejects a retargeted lexical reference slot" {
    const allocator = std.testing.allocator;
    var environment = try Environment.init(allocator, std.testing.io);
    defer environment.deinit();
    _ = try environment.check(.{
        .name = "retargeted_lexical_reference",
        .files = &.{.{ .path = "main.rg", .code =
        \\read_value := (.source: &Int32) -> (.result: Int32) { result = source& }
        \\main := () -> (.status_code: Int32) {
        \\    first: Int32 = 0
        \\    second :: Int32
        \\    alias :: &Int32 = &first
        \\    alias = &second
        \\    status_code = read_value(alias)
        \\}
        }},
        .diagnostic = .{ .message = "cannot read an uninitialized value", .marker = "& }" },
    });
}

test "production compositional safety transports a local borrow in a record argument" {
    const allocator = std.testing.allocator;
    var environment = try Environment.init(allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\Record := (.reference: &Int32)
        \\read := (.input: Record) -> (.result: Int32) { result = input.reference& }
    ;
    try std.testing.expectEqual(@as(i128, 42), try environment.execute(.{
        .name = "lexical_record_reference",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n" ++
            \\main := () -> (.status_code: Int32) {
            \\    source: Int32 = 42
            \\    alias := &source
            \\    record: Record = (.reference = alias)
            \\    status_code = read(record)
            \\}
        }},
    }, .{}));
    _ = try environment.check(.{
        .name = "escaping_lexical_record_reference",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n" ++
            \\forward := (.input: Record) -> (.result: Record) { result = input }
            \\escape := () -> (.result: Record) {
            \\    source: Int32 = 42
            \\    record: Record = (.reference = &source)
            \\    result = forward(record)
            \\}
            \\main := () -> (.status_code: Int32) {
            \\    escaped := escape()
            \\    status_code = read(escaped)
            \\}
        }},
        .diagnostic = .{ .message = "observation depends on storage that cannot escape this function" },
    });
}

test "production compositional safety selects the stored borrow through a record address" {
    const allocator = std.testing.allocator;
    var environment = try Environment.init(allocator, std.testing.io);
    defer environment.deinit();
    try std.testing.expectEqual(@as(i128, 42), try environment.execute(.{
        .name = "borrowed_record_argument",
        .files = &.{.{ .path = "main.rg", .code =
        \\Record := (.reference: &Int32)
        \\read := (.input: &Record) -> (.result: Int32) { result = input&.reference& }
        \\main := () -> (.status_code: Int32) {
        \\    source: Int32 = 42
        \\    record: Record = (.reference = &source)
        \\    status_code = read(&record)
        \\}
        }},
    }, .{}));
    _ = try environment.check(.{
        .name = "heap_allocator_contract",
        .files = &.{.{ .path = "main.rg", .code =
        \\main := () -> () {
        \\    ffi ::= ForeignFunctionInterface()
        \\    heap :: CAllocator = (.ffi = $&ffi)
        \\    allocator ::= Virtual#(Allocator)($&heap)
        \\}
        }},
    });
}

test "production compositional safety writes plain fields of borrowed records with references" {
    const allocator = std.testing.allocator;
    var environment = try Environment.init(allocator, std.testing.io);
    defer environment.deinit();
    try std.testing.expectEqual(@as(i128, 43), try environment.execute(.{
        .name = "borrowed_record_plain_field_store",
        .files = &.{.{ .path = "main.rg", .code =
        \\Inner := (.reference: &Int32, .number: Int32)
        \\Record := (.inner: Inner)
        \\edit := (.destination: $&Record) -> (.result: Int32) {
        \\    unused := destination&.inner.reference
        \\    destination&.inner.number = 42
        \\    result = 1
        \\}
        \\number := (.source: &Record) -> (.result: Int32) { result = source&.inner.number }
        \\run := (.source: &Int32) -> (.result: Int32) {
        \\    record :: Record = (.inner = (.reference = source, .number = 0))
        \\    edited := edit($&record)
        \\    updated := number(&record)
        \\    result = updated + edited
        \\}
        \\main := () -> (.status_code: Int32) {
        \\    source: Int32 = 7
        \\    status_code = run(&source)
        \\}
        }},
        .check_graph = struct {
            fn check(graph: *const @import("global/graph.zig").GlobalSemanticGraph) !void {
                var publisher = FunctionEffects.Publisher.init(allocator, graph);
                defer publisher.deinit();
                for (graph.functions.items, 0..) |function, index| {
                    if (function.body == null or !std.mem.eql(u8, graph.text(graph.declarationSourceName(function.declaration)), "edit")) continue;
                    const publication = try publisher.inferFlow(@enumFromInt(index));
                    for (publication.inputs) |port| try std.testing.expectEqual(@as(usize, 0), port.projections.len);
                    try std.testing.expectEqual(@as(usize, 1), publication.outputs.len);
                    return;
                }
                return error.MissingEffectFunction;
            }
        }.check,
    }, .{}));
}

test "production compositional safety publishes individually written record fields" {
    const allocator = std.testing.allocator;
    var environment = try Environment.init(allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\Inner := (.borrow: &Int32, .number: Int32)
        \\Envelope := (.inner: Inner)
        \\identity := (.value: Int32) -> (.result: Int32) { result = value }
        \\read_value := (.source: &Envelope) -> (.result: Int32) { result = source&.inner.number }
        \\package := (.source: &Int32, .number: Int32) -> (.result: Envelope) {
        \\    result.inner.borrow = source
    ;
    const suffix =
        \\}
        \\main := () -> (.status_code: Int32) {
        \\    source: Int32 = 42
        \\    envelope := package(&source, -1)
        \\    status_code = read_value(&envelope)
        \\}
    ;
    const initialized = prefix ++ "\n" ++
        \\    result.inner.number = identity(number)
        \\    if result.inner.number < 0 { result.inner.number = 0 }
    ++ "\n" ++ suffix;
    try std.testing.expectEqual(@as(i128, 0), try environment.execute(.{
        .name = "record_result_field_initialization",
        .files = &.{.{ .path = "main.rg", .code = initialized }},
    }, .{}));
    const bundled = prefix ++ "\n" ++
        \\    intermediate: Envelope = (.inner = (.borrow = source, .number = 0))
        \\    result = intermediate
    ++ "\n" ++ suffix;
    try std.testing.expectEqual(@as(i128, 0), try environment.execute(.{
        .name = "record_result_from_local_aggregate",
        .files = &.{.{ .path = "main.rg", .code = bundled }},
    }, .{}));
    _ = try environment.check(.{
        .name = "record_result_field_missing_on_one_branch",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n    if number < 0 { result.inner.number = number }\n" ++ suffix }},
        .diagnostic = .{ .message = "cannot return a partially initialized result" },
    });
}

test "compositional Virtual transfers preserve the owner and its cleanup observation" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\Owner := (.number: Int32, .borrow: &Int32)
        \\implement Deinit#(Owner) (.deinit = (.self: $&Owner) -> () { self&.number = self&.borrow& })
        \\Relay#(.T: Type): Contract = (
        \\    .relay: (.self: &T, .item: Owner) -> (.result: Owner) where transfers(result, item)
        \\)
        \\Cell := (.number: Int32)
        \\forward := (.input: Owner) -> (.output: Owner) { output = ~input }
        \\implement Relay#(Cell) (
        \\    .relay = (.self: &Cell, .item: Owner) -> (.result: Owner) {
    ;
    const caller =
        \\    }
        \\)
        \\main := () -> () {
        \\    cell ::= Cell(1)
        \\    handle ::= Virtual#(Relay)(&cell)
        \\    p :: Int32 = 42
        \\    x: Owner = (.number = 1, .borrow = &p)
        \\    z := relay(&handle, ~x)
    ;
    const valid = prefix ++ "\n        result = forward(~item)\n" ++ caller;
    _ = try environment.check(.{
        .name = "virtual_forward_owner",
        .files = &.{.{ .path = "main.rg", .code = valid ++ "\n}" }},
    });
    _ = try environment.check(.{
        .name = "virtual_forward_expired",
        .files = &.{.{ .path = "main.rg", .code = valid ++ "\n    target :: Int32\n    relocate($&p, $&target)\n}" }},
        .diagnostic = .{ .message = "reference observes an expired storage generation", .marker = "& })" },
    });
    _ = try environment.check(.{
        .name = "virtual_rebuilt_owner",
        .files = &.{.{ .path = "main.rg", .code = prefix ++
            "\n        old ::= ~item\n        result = (.number = 1, .borrow = old.borrow)\n" ++ caller ++ "\n}" }},
        .diagnostic = .{ .message = "cannot prove transfers" },
    });
}

test "compositional Virtual exact transport grants no access to the captured referent" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\Item := (.counter: $&Int32)
        \\implement Deinit#(Item) (.deinit = (.self: $&Item) -> () { self&.counter& = 1 })
        \\Relay#(.T: Type): Contract = (
        \\    .relay: (.self: &T, .item: Item) -> (.result: Item) where {
        \\        transfers(result, item)
        \\        no_access()
        \\    }
        \\)
        \\Cell := (.number: Int32)
        \\implement Relay#(Cell) (
        \\    .relay = (.self: &Cell, .item: Item) -> (.result: Item) {
        \\        hidden ::= item.counter&
    ;
    const suffix =
        \\    }
        \\)
        \\main := () -> () {
        \\    cell ::= Cell(1)
        \\    rejected ::= Virtual#(Relay)(&cell)
        \\}
    ;
    for ([_][]const u8{ "result = ~item", "abort" }) |exit| {
        const source = try std.mem.concat(std.testing.allocator, u8, &.{ prefix, "\n        ", exit, "\n", suffix });
        defer std.testing.allocator.free(source);
        _ = try environment.check(.{
            .name = "hidden_transfer_read",
            .files = &.{.{ .path = "main.rg", .code = source }},
            .diagnostic = .{ .message = "cannot prove its declared access bounds", .marker = "Virtual#(Relay)(&cell)" },
        });
    }
}

test "production compositional safety bounds Virtual observations by the active outcome" {
    const allocator = std.testing.allocator;
    var environment = try Environment.init(allocator, std.testing.io);
    defer environment.deinit();
    const interface =
        \\Factory := (.number: Int32)
        \\Owner := (.capture: &Factory)
        \\implement Deinit#(Owner) (
        \\    .deinit = (.self: $&Owner) -> () {}
        \\)
        \\Outcome: Type = (..some Owner, ..none)
        \\Maker#(.T: Type): Contract = (
        \\    .create: (.self: &T, .other: &Factory, .success: Bool) -> (.result: Outcome) where {
    ;
    const start =
        \\    }
        \\)
        \\implement Maker#(Factory) (
        \\    .create = (.self: &Factory, .other: &Factory, .success: Bool) -> (.result: Outcome) {
        \\        if success {
    ;
    const end =
        \\            result = ..some ~value
        \\        } else {
        \\            result = ..none
        \\        }
        \\    }
        \\)
        \\main := () -> () {
        \\    factory: Factory = (.number = 0)
        \\    handle := Virtual#(Maker)(&factory)
        \\}
    ;
    const implementation = start ++ "\n            value: Owner = (.capture = other)\n" ++ end;
    const restricted = start ++ "\n" ++
        \\            bounded ::= depend_on#(.t: &Factory)(
        \\                .value = other, .on = erase_reference#(.t: Factory)(.base = self).reference
        \\            ).result
        \\            value: Owner = (.capture = bounded)
    ++ "\n" ++ end;
    inline for (.{ "other, self", "other", "self" }, 0..) |dependencies, index| {
        _ = try environment.check(.{
            .name = std.fmt.comptimePrint("virtual_restricted_result_{d}", .{index}),
            .files = &.{.{ .path = "main.rg", .code = interface ++
                "\n        on result ..some { owns(result) depends_on(result, " ++ dependencies ++ ") }\n" ++ restricted }},
            .diagnostic = if (index == 0) null else .{ .message = "Virtual implementation returns a dependency outside the declared output contract" },
        });
    }
    _ = try environment.check(.{
        .name = "virtual_observation_allowed",
        .files = &.{.{ .path = "main.rg", .code = interface ++ "\n        on result ..some { owns(result) depends_on(result, other) }\n" ++ implementation }},
    });
    _ = try environment.check(.{
        .name = "virtual_observation_does_not_grant_custody",
        .files = &.{.{ .path = "main.rg", .code = interface ++ "\n        on result ..some { depends_on(result, other) }\n" ++ implementation }},
        .diagnostic = .{ .message = "Virtual implementation does not prove the declared output ownership" },
    });
    inline for (.{ "on result ..none { depends_on(result, other) } on result ..some { owns(result) }", "on result ..some { owns(result) depends_on(result, self) }", "on result ..some { owns(result) }" }, 0..) |clause, index| {
        _ = try environment.check(.{
            .name = std.fmt.comptimePrint("virtual_observation_rejected_{d}", .{index}),
            .files = &.{.{ .path = "main.rg", .code = interface ++ "\n        " ++ clause ++ "\n" ++ implementation }},
            .diagnostic = .{ .message = "Virtual implementation returns a dependency outside the declared output contract" },
        });
    }
}

test "production compositional safety verifies outcome-dependent Virtual custody" {
    const allocator = std.testing.allocator;
    var environment = try Environment.init(allocator, std.testing.io);
    defer environment.deinit();
    const interface =
        \\Owner := (.number: Int32)
        \\implement Deinit#(Owner) (
        \\    .deinit = (.self: $&Owner) -> () { self&.number = self&.number + 1 }
        \\)
        \\Outcome: Type = (..some Owner, ..none)
        \\Factory := (.number: Int32)
        \\Maker#(.T: Type): Contract = (
        \\    .create: (.self: &T, .success: Bool) -> (.result: Outcome) where {
    ;
    const factory =
        \\    }
        \\)
        \\implement Maker#(Factory) (
        \\    .create = (.self: &Factory, .success: Bool) -> (.result: Outcome) {
        \\        if success {
        \\            value: Owner = (.number = self&.number)
        \\            result = ..some ~value
        \\        } else {
        \\            result = ..none
        \\        }
        \\    }
        \\)
    ;
    const implementation = factory ++
        \\
        \\main := () -> () {
        \\    factory: Factory = (.number = 0)
        \\    handle := Virtual#(Maker)(&factory)
        \\    first ::= create(&handle, true)
        \\    match first {
        \\        ..some ~payload {}
        \\        ..none {}
        \\    }
        \\    second ::= create(&handle, false)
        \\}
    ;
    _ = try environment.check(.{
        .name = "virtual_choice_declares_custody_on_success",
        .files = &.{.{ .path = "main.rg", .code = interface ++ "\n        on result ..some { owns(result) }\n" ++ implementation }},
    });
    _ = try environment.check(.{
        .name = "virtual_choice_lacks_declared_custody_on_failure",
        .files = &.{.{ .path = "main.rg", .code = interface ++ "\n        on result ..none { owns(result) }\n" ++ implementation }},
        .diagnostic = .{ .message = "Virtual implementation does not prove the declared output ownership" },
    });
    _ = try environment.check(.{
        .name = "virtual_custody_without_acquisition",
        .files = &.{.{ .path = "main.rg", .code = interface ++ "\n        reads(self) on result ..some { acquires(result) }\n" ++ implementation }},
        .diagnostic = .{ .message = "must prove acquires(output) returns one fresh acquisition receipt" },
    });
    _ = try environment.check(.{
        .name = "virtual_choice_closed_custody",
        .files = &.{.{ .path = "main.rg", .code = interface ++ "\n        reads(self) on result ..some { owns(result) }\n" ++ implementation }},
    });
    _ = try environment.check(.{
        .name = "virtual_choice_closed_missing_custody",
        .files = &.{.{ .path = "main.rg", .code = interface ++ "\n        reads(self) on result ..none {}\n" ++ implementation }},
        .diagnostic = .{ .message = "Virtual implementation does not prove the declared output ownership" },
    });
    _ = try environment.check(.{
        .name = "virtual_choice_closed_hidden_read",
        .files = &.{.{ .path = "main.rg", .code = interface ++ "\n        no_access() on result ..some { owns(result) }\n" ++ implementation }},
        .diagnostic = .{ .message = "Virtual implementation cannot prove its declared access bounds" },
    });
    _ = try environment.check(.{
        .name = "virtual_choice_closed_expired_observation",
        .files = &.{.{ .path = "main.rg", .code = interface ++ "\n        reads(self) on result ..some { owns(result) }\n" ++ factory ++
            \\
            \\main := () -> () {
            \\    factory: Factory = (.number = 7)
            \\    handle := Virtual#(Maker)(&factory)
            \\    first ::= create(&handle, true)
            \\    match first {
            \\        ..some ~payload {
            \\            saved ::= &payload.number
            \\            moved ::= ~payload
            \\            if saved& == 0 { abort }
            \\        }
            \\        ..none {}
            \\    }
            \\}
        }},
        .diagnostic = .{ .message = "reference observes an expired storage generation" },
    });
}

test "compositional Virtual callers never project private custody through a closed method" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\Item := (.number: Int32)
        \\drops :: Int32 = 0
        \\implement Deinit#(Item) (
        \\    .deinit = (.self: $&Item) -> () { drops = drops * 10 + self&.number }
        \\)
        \\Outcome: Type = (..some Item, ..none)
        \\Maker#(.T: Type): Contract = (
        \\    .make: (.self: &T) -> (.result: Outcome) where {
        \\        no_access()
        \\        on result ..some { owns(result) }
        \\    }
        \\)
        \\Vault := (.kept: Outcome)
        \\implement Maker#(Vault) (
        \\    .make = (.self: &Vault) -> (.result: Outcome) {
        \\        fresh ::= Item(3)
        \\        result = ..some ~fresh
        \\    }
        \\)
        \\Empty := (.unused: Int32)
        \\implement Maker#(Empty) (
        \\    .make = (.self: &Empty) -> (.result: Outcome) { result = ..none }
        \\)
        \\forward := (.handle: &Virtual#(Maker)) -> (.result: Outcome) { result = make(handle) }
        \\use := (.handle: &Virtual#(Maker)) -> () { owner ::= forward(handle) }
        \\run := () -> () {
        \\    saved ::= Item(7)
        \\    vault ::= Vault(..some ~saved)
        \\    handle := Virtual#(Maker)(&vault)
    ;
    const suffix =
        \\    use(&handle)
        \\    if drops != 3 { abort }
        \\}
        \\main := () -> (.status_code: Int32) {
        \\    run()
        \\    status_code = drops
        \\}
    ;
    inline for (.{ false, true }) |another| {
        try std.testing.expectEqual(@as(i128, 37), try environment.execute(.{
            .name = if (another) "virtual_private_custody_many" else "virtual_private_custody_one",
            .files = &.{.{ .path = "main.rg", .code = prefix ++ (if (another) "\n    empty ::= Empty(0)\n    other := Virtual#(Maker)(&empty)" else "") ++ "\n" ++ suffix }},
        }, .{}));
    }
}

test "production compositional safety publishes observations only in the active owning variant" {
    const allocator = std.testing.allocator;
    var environment = try Environment.init(allocator, std.testing.io);
    defer environment.deinit();
    _ = try environment.check(.{
        .name = "owning_choice_observation",
        .files = &.{.{ .path = "main.rg", .code =
        \\Owner := (.observation: &Int32)
        \\implement Deinit#(Owner) (.deinit = (.self: $&Owner) -> () {})
        \\Outcome: Type = (..some Owner, ..none)
        \\make := (.source: &Int32, .success: Bool) -> (.result: Outcome) {
        \\    if success {
        \\        value: Owner = (.observation = source)
        \\        result = ..some ~value
        \\    } else {
        \\        result = ..none
        \\    }
        \\}
        \\main := () -> () {
        \\    source: Int32 = 0
        \\    first ::= make(&source, true)
        \\    match first {
        \\        ..some ~payload {}
        \\        ..none {}
        \\    }
        \\    second ::= make(&source, false)
        \\}
        }},
        .check_graph = struct {
            fn check(graph: *const @import("global/graph.zig").GlobalSemanticGraph) !void {
                const Effect = @import("safety/effect_summary.zig").EffectSummary;
                const function = for (graph.functions.items, 0..) |item, index| {
                    if (item.body != null and std.mem.eql(u8, graph.text(graph.declarationSourceName(item.declaration)), "make"))
                        break @as(@import("global/graph.zig").GlobalFunctionId, @enumFromInt(index));
                } else return error.MissingEffectFunction;
                var publisher = FunctionEffects.Publisher.init(allocator, graph);
                defer publisher.deinit();
                const publication = try publisher.inferFlow(function);
                const count = publication.inputs.len + publication.outputs.len;
                const mapping = try allocator.alloc(u32, count);
                defer allocator.free(mapping);
                const input = try allocator.alloc(Effect.Value, count);
                defer allocator.free(input);
                const output = try allocator.alloc(Effect.Value, count);
                defer allocator.free(output);
                const observed: Effect.Value = .{ .generation = .{ .invocation = 0, .name = 37 } };
                const source_region = publication.inputs[0].property.region;
                const origin: Effect.Value = .{ .reference_origin = source_region };
                for ([_]bool{ false, true }) |success| {
                    var reached = false;
                    for (publication.effects.effects.items) |*effect| {
                        for (effect.ports, input, mapping) |property, *slot, *mapped| {
                            mapped.* = property.region;
                            slot.* = switch (property.kind) {
                                .generation, .generation_snapshot => observed,
                                .reference_origin => origin,
                                .custody, .value_custody => .{ .custody = null },
                                .control => .{ .boolean = success },
                                else => .{ .boolean = true },
                            };
                        }
                        switch (try effect.executeChecked(allocator, mapping, input, output, 1)) {
                            .disabled => continue,
                            .failure => return error.UnexpectedDiagnostic,
                            .normal => reached = true,
                        }
                        for (publication.outputs, output[publication.inputs.len..]) |port, actual| {
                            switch (port.property.kind) {
                                .reference_origin => try std.testing.expectEqualDeep(if (success) origin else .absent_observation, actual),
                                .generation_snapshot => try std.testing.expectEqualDeep(if (success) observed else .absent_observation, actual),
                                .backing_valid => try std.testing.expectEqual(success, actual.boolean),
                                .value_custody => try std.testing.expectEqual(success, actual.custody != null),
                                else => {},
                            }
                        }
                    }
                    try std.testing.expect(reached);
                }
            }
        }.check,
    });
}

test "production compositional safety writes through a selected observation" {
    const allocator = std.testing.allocator;
    var environment = try Environment.init(allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\Cell := (.number: Int32)
        \\Handle := (.reference: $&Cell)
        \\select_handle := (.left: $&Cell, .right: $&Cell, .flag: Bool) -> (.result: Handle) {
        \\    if flag { result = (.reference = left) } else { result = (.reference = right) }
        \\}
        \\write_selected := (.left: $&Cell, .right: $&Cell, .flag: Bool) -> () {
        \\    selected := select_handle(left, right, flag)
        \\    selected.reference&.number = 42
        \\}
        \\main := () -> (.status_code: Int32) {
        \\    left :: Cell = (.number = 1)
    ;
    const suffix =
        \\    status_code = left.number - right.number
        \\}
    ;
    inline for ([_]bool{ true, false }) |left| {
        const call = if (left)
            "\n    write_selected($&left, $&right, true)\n"
        else
            "\n    write_selected($&left, $&right, false)\n";
        const expected: i128 = if (left) 40 else -41;
        try std.testing.expectEqual(expected, try environment.execute(.{
            .name = if (left) "write_selected_left" else "write_selected_right",
            .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n    right :: Cell = (.number = 2)\n" ++ call ++ suffix }},
        }, .{}));
    }
    const read_modify_write = try std.mem.replaceOwned(
        u8,
        allocator,
        prefix ++ "\n    right :: Cell = (.number = 2)\n    write_selected($&left, $&right, true)\n" ++ suffix,
        "selected.reference&.number = 42",
        "selected.reference&.number = selected.reference&.number + 40",
    );
    defer allocator.free(read_modify_write);
    try std.testing.expectEqual(@as(i128, 39), try environment.execute(.{
        .name = "read_modify_write_selected_field",
        .files = &.{.{ .path = "main.rg", .code = read_modify_write }},
    }, .{}));
    _ = try environment.check(.{
        .name = "write_selected_uninitialized_field",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n    right :: Cell\n    write_selected($&left, $&right, false)\n    status_code = 0\n}\n" }},
        .diagnostic = .{ .message = "cannot write a field or element of an uninitialized value" },
    });
}

test "production compositional safety initializes storage selected by a call argument" {
    const allocator = std.testing.allocator;
    var environment = try Environment.init(allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\Handle := (.reference: $&Int32)
        \\select_handle := (.left: $&Int32, .right: $&Int32, .flag: Bool) -> (.result: Handle) {
        \\    if flag { result = (.reference = left) } else { result = (.reference = right) }
        \\}
        \\initialize := (.target: $&Int32) -> () { target& = 42 }
        \\probe := (.flag: Bool) -> (.result: Int32) {
        \\    left :: Int32
        \\    right :: Int32
        \\    selected := select_handle($&left, $&right, flag)
    ;
    const initialize = "\n    initialize(selected.reference)";
    const entry = "\n}\nmain := () -> (.status_code: Int32) { status_code = probe(false) }\n";
    try std.testing.expectEqual(@as(i128, 42), try environment.execute(.{
        .name = "initialize_selected_storage_through_call",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ initialize ++ "\n    result = selected.reference&" ++ entry }},
    }, .{}));
    _ = try environment.check(.{
        .name = "selected_call_does_not_initialize_unselected_storage",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ initialize ++ "\n    result = left" ++ entry }},
        .diagnostic = .{ .message = "cannot read an uninitialized value" },
    });
    _ = try environment.check(.{
        .name = "selected_call_cannot_initialize_expired_storage",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ initialize ++
            "\n    destination :: Int32\n    relocate(.source = $&right, .destination = $&destination)" ++
            initialize ++ "\n    result = 0" ++ entry }},
        .diagnostic = .{ .message = "reference observes an expired storage generation" },
    });
}

test "production compositional safety evaluates completed record fields under lexical assumptions" {
    const allocator = std.testing.allocator;
    var environment = try Environment.init(allocator, std.testing.io);
    defer environment.deinit();
    try std.testing.expectEqual(@as(i128, 42), try environment.execute(.{
        .name = "record_with_lexical_candidates",
        .files = &.{.{ .path = "main.rg", .code =
        \\Cell := (.number: Int32)
        \\read := (.source: &Int32) -> (.result: Int32) {
        \\    assume source
        \\    cell: Cell = (.number = source&)
        \\    result = cell.number
        \\}
        \\main := () -> (.status_code: Int32) {
        \\    value: Int32 = 42
        \\    status_code = read(&value)
        \\}
        }},
    }, .{}));
}

test "compositional typed selection through a borrowed record retains the backing and anchor" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\Box := (.storage: Allocation)
        \\select := (.box: &Box) -> () {
        \\    raw ::= raw_pointer#(.t: UIntNative)(.address = box&.storage.data.address).raw
        \\    index: ?UIntNative = ..some(.value = 0)
        \\    selected ::= trusted_establish_allocation_slot#(.t: UIntNative)(
        \\        .allocation = &box&.storage, .slot = raw, .anchor = box&.storage.anchor, .index = index
        \\    ).reference
    ;
    const suffix =
        \\}
        \\main := () -> () {
        \\    ffi ::= ForeignFunctionInterface()
        \\    heap :: CAllocator = (.ffi = $&ffi)
        \\    attempt ::= allocate#(.t: UIntNative)(.self = $&heap, .count = 4)
        \\    match attempt {
        \\        ..error _ {}
        \\        ..ok ~owner {
        \\            box: Box = (.storage = ~owner)
        \\            select(&box)
        \\        }
        \\    }
        \\}
    ;
    _ = try environment.check(.{
        .name = "nested_storage_selection",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n" ++ suffix }},
    });
    _ = try environment.check(.{
        .name = "nested_storage_uninitialized",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n    read ::= selected&\n" ++ suffix }},
        .diagnostic = .{ .message = "access through a lifetime dependency without a distinct storage target" },
    });
}

test "compositional typed selection in a heap loop does not initialize its elements" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\forward := (.input: &UIntNative) -> (.result: &UIntNative) { result = input }
        \\main := () -> () {
        \\    ffi ::= ForeignFunctionInterface()
        \\    heap :: CAllocator = (.ffi = $&ffi)
        \\    i :: UIntNative = 0
        \\    while i < 10000 {
        \\        attempt ::= allocate#(.t: UIntNative)(.self = $&heap, .count = 4)
        \\        match attempt {
        \\            ..error _ {}
        \\            ..ok ~owner {
        \\                raw ::= raw_pointer#(.t: UIntNative)(.address = owner.data.address).raw
        \\                index: ?UIntNative = ..some(.value = 0)
        \\                selected ::= trusted_establish_allocation_slot#(.t: UIntNative)(
        \\                    .allocation = &owner, .slot = raw, .anchor = owner.anchor, .index = index
        \\                ).reference
        \\                forwarded ::= forward(selected)
    ;
    const suffix =
        \\            }
        \\        }
        \\        i = i + 1
        \\    }
        \\}
    ;
    _ = try environment.check(.{
        .name = "typed_heap_selection",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n" ++ suffix }},
    });
    _ = try environment.check(.{
        .name = "uninitialized_typed_heap_selection",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\nread ::= forwarded&\n" ++ suffix }},
        .diagnostic = .{ .message = "access through a lifetime dependency without a distinct storage target" },
    });
}

test "compositional opaque extraction binds an unknown decision once" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const setup =
        \\take := (.owner: $&Allocation, .bit: Bool) -> (.value: UIntNative) {
        \\    raw ::= raw_pointer#(.t: Bool)(.address = owner&.data.address).raw
        \\    index: ?UIntNative = ..some(.value = 0)
        \\    destination ::= trusted_establish_allocation_slot#(.t: Bool)(
        \\        .allocation = owner, .slot = raw, .anchor = owner&.anchor, .index = index
        \\    ).reference
        \\    trusted_opaque_move_in#(.t: Bool, .storage_type: Allocation)(.storage = owner, .destination = destination, .source = bit)
        \\    selected ::= trusted_establish_allocation_slot#(.t: Bool)(
        \\        .allocation = owner, .slot = raw, .anchor = owner&.anchor, .index = index
        \\    ).reference
    ;
    const transfer = setup ++ "\n" ++
        \\    flag ::= trusted_opaque_move_out#(.t: Bool, .storage_type: Allocation)(.storage = owner, .slot = selected).result
    ;
    const caller =
        \\}
        \\main := () -> () {
        \\    ffi ::= ForeignFunctionInterface()
        \\    heap :: CAllocator = (.ffi = $&ffi)
        \\    attempt ::= allocate#(.t: Bool)(.self = $&heap, .count = 4)
        \\    match attempt {
        \\        ..error _ { abort }
        \\        ..ok ~owner {
        \\            other ::= take(.owner = $&owner, .bit = false)
        \\            value ::= take(.owner = $&owner, .bit = true)
        \\        }
        \\    }
        \\}
    ;
    const use_again = "again ::= trusted_opaque_move_out#(.t: Bool, .storage_type: Allocation)(.storage = owner, .slot = selected).result";
    const finish = "\n    value = 42\n" ++ caller;
    _ = try environment.check(.{
        .name = "opaque_correlated_decision",
        .files = &.{.{ .path = "main.rg", .code = transfer ++ "\n    if flag { if flag {} else { " ++ use_again ++ " } }" ++ finish }},
    });
    inline for (.{ "if flag { ", "if flag {} else { " }, 0..) |branch, i| {
        _ = try environment.check(.{
            .name = if (i == 0) "opaque_true" else "opaque_false",
            .files = &.{.{ .path = "main.rg", .code = transfer ++ "\n    " ++ branch ++ use_again ++ " }" ++ finish }},
            .diagnostic = .{ .message = "opaque transfer requires an available slot selection" },
        });
    }
}

test "compositional lifetime support in loops keeps independent anchors through calls" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\Holder := (.view: &UInt32)
        \\again := (.input: &UInt32, .limit: &Any) -> (.view: &UInt32) {
        \\    view = restrict_reference#(&UInt32)(.input = input, .on = limit).reference
        \\}
        \\main := () -> (.status_code: Int32 = 0) {
        \\    value :: UInt32 = 42
        \\    first :: UInt8 = 0
        \\    second :: UInt8 = 0
        \\    old :: UInt8
        \\    a ::= erase_reference#(UInt8)(.base = &first).reference
        \\    b ::= erase_reference#(UInt8)(.base = &second).reference
        \\    current :: Holder = (.view = &value)
        \\    i :: UIntNative = 0
        \\    while i < 3 {
    ;
    const combine = prefix ++ "\n" ++
        \\        left ::= again(.input = current.view, .limit = a).view
        \\        right ::= again(.input = current.view, .limit = b).view
    ;
    const update =
        \\        current = (.view = again(.input = left, .limit = both).view)
        \\        i = i + 1
        \\    }
    ;
    const nested = combine ++ "\n        both ::= erase_reference#(UInt32)(.base = right).reference\n" ++ update;
    const read = "\n    if current.view& != 42 { abort }\n";
    try std.testing.expectEqual(@as(i128, 0), try environment.execute(.{
        .name = "repeated_anchors",
        .files = &.{.{ .path = "main.rg", .code = nested ++ read ++ "}" }},
    }, .{}));
    // A type-changing view hides the exact target, but cannot hide the
    // temporal support behind another opaque operation on each iteration.
    const retyped = combine ++ "\n" ++
        \\        view ::= trusted_reinterpret_reference#(.from: UInt32, .to: Int32)(.base = right)
        \\        both ::= erase_reference#(Int32)(.base = view).reference
    ;
    const expired = retyped ++ "\n" ++ update ++ "\n    relocate($&second, $&old)" ++ read ++ "}";
    _ = try environment.check(.{
        .name = "expired_through_view",
        .files = &.{.{ .path = "main.rg", .code = expired }},
        .diagnostic = .{ .message = "reference observes an expired storage generation", .marker = "view& != 42" },
    });
    inline for (.{ "first", "second" }) |anchor| {
        _ = try environment.check(.{
            .name = "expired_" ++ anchor,
            .files = &.{.{ .path = "main.rg", .code = nested ++ "\n    relocate($&" ++ anchor ++ ", $&old)" ++ read ++ "    abort\n}" }},
            .diagnostic = .{ .message = "reference observes an expired storage generation", .marker = "view& != 42" },
        });
    }
    const ephemeral = prefix ++ "\n" ++
        \\        key :: UInt8 = 0
        \\        limit ::= erase_reference#(UInt8)(.base = &key).reference
        \\        current = (.view = again(.input = current.view, .limit = limit).view)
        \\        i = i + 1
        \\    }
    ;
    try std.testing.expectEqual(@as(i128, 0), try environment.execute(.{
        .name = "discard_expired",
        .files = &.{.{ .path = "main.rg", .code = ephemeral ++ "\n}" }},
    }, .{}));
    _ = try environment.check(.{
        .name = "use_expired",
        .files = &.{.{ .path = "main.rg", .code = ephemeral ++ read ++ "}" }},
        .diagnostic = .{ .message = "reference requires live backing storage", .marker = "view& != 42" },
    });
}

test "compositional slot observations retain the establishing bound through use and calls" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\read := (.source: &UInt32) -> (.value: UInt32) { value = source& }
        \\main := () -> (.status_code: Int32 = 0) {
        \\    ffi ::= ForeignFunctionInterface()
        \\    release ::= Virtual#(Deallocator)($&ffi)
        \\    anchor ::= erase_reference#(ForeignFunctionInterface)(.base = $&ffi).reference
        \\    parent :: UInt8 = 0
        \\    other :: UInt8
        \\    key ::= erase_reference#(UInt8)(.base = &parent).reference
        \\    attempt ::= acquire_heap_storage(.size = 32, .alignment = 8, .ffi = $&ffi)
        \\    match attempt {
        \\        ..error _ { abort }
        \\        ..ok ~item {
        \\            range ::= establish_allocation(.storage = ~item, .size = 16, .alignment = 8, .deallocator = release, .anchor = key).allocation
        \\            word: UInt32 = 41
        \\            raw ::= raw_pointer#(UInt32)(.address = range.data.address).raw
        \\            slot ::= trusted_establish_allocation_slot#(UInt32)(.allocation = &range, .slot = raw, .anchor = anchor).reference
        \\            trusted_opaque_move_in#(UInt32, Allocation)(.storage = $&range, .destination = slot, .source = word)
        \\            again ::= trusted_establish_allocation_slot#(UInt32)(.allocation = &range, .slot = raw, .anchor = anchor).reference
        \\            saved ::= trusted_opaque_borrow#(UInt32)(.slot = again, .on = anchor).reference
    ;
    const end = "\n        }\n    }\n}";
    const local = "\n            if saved& != 41 { abort }";
    const indirect = "\n            if read(.source = saved).value != 41 { abort }";
    try std.testing.expectEqual(@as(i128, 0), try environment.execute(.{
        .name = "live_bounds",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ local ++ indirect ++ "\n            deinit(.self = $&range)" ++ end }},
    }, .{}));
    // Suppress normal cleanup. A use must check both generations even
    // when no later access to the owner could reveal the expired bound.
    const expired = prefix ++ "\n            relocate($&parent, $&other)";
    const stop = "\n            abort" ++ end;
    _ = try environment.check(.{
        .name = "unused_after_expiry",
        .files = &.{.{ .path = "main.rg", .code = expired ++ stop }},
    });
    inline for (.{ local, indirect }, .{ "saved& != 41", "& }" }, .{ "expired_local", "expired_callee" }) |use, marker, name| {
        _ = try environment.check(.{
            .name = name,
            .files = &.{.{ .path = "main.rg", .code = expired ++ use ++ stop }},
            .diagnostic = .{ .message = "reference observes an expired storage generation", .marker = marker },
        });
    }
}

test "compositional opaque owner membership survives only a matched linear transfer" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    // The logical domain is independent of the allocation and anchor.
    // Only the caller knows whether the two domain parameters coincide.
    const setup =
        \\Item := (.counter: $&Int32, .weight: Int32)
        \\implement Deinit#(Item) (
        \\    .deinit = (.self: $&Item) -> () {
        \\        self&.counter& = self&.counter& + self&.weight
        \\    }
        \\)
        \\run := (.owner: $&Allocation, .a: $&Int32, .b: $&Int32) -> () {
        \\    raw ::= raw_pointer#(.t: Item)(.address = owner&.data.address).raw
        \\    index: ?UIntNative = ..some(.value = 0)
        \\    destination ::= trusted_establish_allocation_slot#(.t: Item)(
        \\        .allocation = owner, .slot = raw, .anchor = owner&.anchor, .index = index
        \\    ).reference
        \\    tmp :: Int32 = 0
        \\    alt :: Int32
        \\    first ::= Item($&tmp, 3)
        \\
    ;
    const empty = "    trusted_opaque_mark_empty(.storage = a)\n";
    const put = "    trusted_opaque_move_in#(Item, Int32)(.storage = a, .destination = destination, .source = ~first)\n";
    const select = "trusted_establish_allocation_slot#(Item)(.allocation = owner, .slot = raw, .anchor = owner&.anchor, .index = index).reference\n";
    const selected = "    selected ::= " ++ select;
    const take = "    value ::= trusted_opaque_move_out#(Item, Int32)(.storage = b, .slot = selected).result\n";
    const drain = selected ++ take ++ empty;
    const destroy = "    deinit(.self = $&value)\n";
    const renew = "    relocate($&tmp, $&alt)\n";
    const caller =
        \\}
        \\main := () -> () {
        \\    ffi ::= ForeignFunctionInterface()
        \\    heap :: CAllocator = (.ffi = $&ffi)
        \\    attempt ::= allocate#(.t: Item)(.self = $&heap, .count = 1)
        \\    match attempt {
        \\        ..error _ { abort }
        \\        ..ok ~owner {
        \\            x :: Int32 = 0
        \\            y :: Int32 = 0
        \\
    ;
    const same = caller ++ "            run($&owner, $&x, $&x)\n        }\n    }\n}\n";
    const different = caller ++ "            run($&owner, $&x, $&y)\n        }\n    }\n}\n";
    const full = setup ++ empty ++ put;
    const closed = full ++ drain ++ destroy;
    _ = try environment.check(.{
        .name = "opaque_owner_alias",
        .files = &.{.{ .path = "main.rg", .code = closed ++ same }},
    });
    // The last extraction transfers the capture to the result. The
    // pending empty checkpoint still protects the domain and its bounds.
    _ = try environment.check(.{
        .name = "retire_after_extracted_cleanup",
        .files = &.{.{ .path = "main.rg", .code = full ++ selected ++ take ++ destroy ++ renew ++ empty ++ same }},
    });
    const stop = "    abort\n";
    _ = try environment.check(.{
        .name = "opaque_owner_no_return",
        .files = &.{.{ .path = "main.rg", .code = full ++ stop ++ same }},
    });
    // Retirement through b must be checked against the logical domain
    // a, even though neither is the allocation or the captured counter.
    const cut = full ++ "    relocate(b, $&alt)\n" ++ stop;
    _ = try environment.check(.{
        .name = "retire_other_parameter",
        .files = &.{.{ .path = "main.rg", .code = cut ++ different }},
    });
    const domain = "opaque transfer requires a matching domain, backing and lifetime bound";
    const stale = "reference observes an expired storage generation";
    const retained = "opaque storage must be drained and marked empty before this effect";
    const twice = "    reopened ::= " ++ select ++ "    again ::= trusted_opaque_move_out#(Item, Int32)(.storage = b, .slot = reopened).result\n";
    const other_bound = "    selected ::= trusted_establish_allocation_slot#(Item)(.allocation = owner, .slot = raw, .anchor = &tmp, .index = index).reference\n";
    for ([_]struct { []const u8, []const u8, []const u8 }{
        .{ "different_domain", closed ++ different, domain },
        .{ "different_anchor", full ++ other_bound ++ take ++ empty ++ destroy ++ same, domain },
        .{ "unknown_population", setup ++ put ++ drain ++ destroy ++ same, domain },
        .{ "false_empty", full ++ empty ++ drain ++ destroy ++ same, "opaque storage still contains a live value" },
        .{ "second_take", full ++ selected ++ take ++ twice ++ empty ++ destroy ++ same, "opaque storage has no retained value to extract" },
        .{ "spent_selection", full ++ "    selected ::= destination\n" ++ take ++ empty ++ destroy ++ same, "opaque transfer requires an available slot selection" },
        .{ "stale_before_put", setup ++ renew ++ empty ++ put ++ drain ++ destroy ++ same, stale },
        .{ "stale_after_take", full ++ drain ++ renew ++ destroy ++ same, stale },
        .{ "expired_after_take_before_checkpoint", full ++ selected ++ take ++ renew ++ empty ++ destroy ++ same, stale },
        .{ "retire_domain_alias", cut ++ same, retained },
        .{ "hidden_before_abort", full ++ renew ++ stop ++ same, retained },
        .{ "undrained", full ++ same, retained },
    }) |case| {
        _ = try environment.check(.{
            .name = case[0],
            .files = &.{.{ .path = "main.rg", .code = case[1] }},
            .diagnostic = .{ .message = case[2] },
        });
    }
}

test "compositional opaque transfer checks both lifetimes and consumes its selected handle" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const setup =
        \\take := (.owner: $&Allocation) -> (.value: UIntNative) {
        \\    raw ::= raw_pointer#(.t: UIntNative)(.address = owner&.data.address).raw
        \\    index: ?UIntNative = ..some(.value = 0)
        \\    destination ::= trusted_establish_allocation_slot#(.t: UIntNative)(
        \\        .allocation = owner, .slot = raw, .anchor = owner&.anchor, .index = index
        \\    ).reference
        \\    trusted_opaque_move_in#(.t: UIntNative, .storage_type: Allocation)(.storage = owner, .destination = destination, .source = 42)
        \\    selected ::= trusted_establish_allocation_slot#(.t: UIntNative)(
        \\        .allocation = owner, .slot = raw, .anchor = owner&.anchor, .index = index
        \\    ).reference
    ;
    const transfer = setup ++ "\n" ++
        \\    value = trusted_opaque_move_out#(.t: UIntNative, .storage_type: Allocation)(.storage = owner, .slot = selected).result
    ;
    const caller =
        \\}
        \\main := () -> () {
        \\    ffi ::= ForeignFunctionInterface()
        \\    heap :: CAllocator = (.ffi = $&ffi)
        \\    i :: UIntNative = 0
        \\    while i < 10000 {
        \\        attempt ::= allocate#(.t: UIntNative)(.self = $&heap, .count = 4)
        \\        match attempt {
        \\            ..error _ {}
        \\            ..ok ~owner {
        \\                value ::= take(.owner = $&owner)
        \\                if value != 42 { abort }
        \\            }
        \\        }
        \\        i = i + 1
        \\    }
        \\}
    ;
    _ = try environment.check(.{
        .name = "typed_heap_round_trip",
        .files = &.{.{ .path = "main.rg", .code = transfer ++ "\n" ++ caller }},
    });
    const bounded = setup ++ "\n" ++
        \\    lifetime :: Int32 = 1
        \\    view ::= read_reference#(UIntNative)(.base = selected).reference
        \\    bounded ::= restrict_reference#(&UIntNative)(.input = view, .on = erase_reference#(Int32)(.base = &lifetime).reference).reference
        \\    loan ::= trusted_opaque_borrow#(UIntNative)(.slot = bounded, .on = owner&.anchor).reference
    ;
    _ = try environment.check(.{
        .name = "typed_heap_bounded_loan",
        .files = &.{.{ .path = "main.rg", .code = bounded ++ "\n    value = loan&\n" ++ caller }},
    });
    _ = try environment.check(.{
        .name = "typed_heap_expired_loan",
        .files = &.{.{ .path = "main.rg", .code = bounded ++ "\n    other :: Int32\n    relocate($&lifetime, $&other)\n    value = loan&\n" ++ caller }},
        .diagnostic = .{ .message = "reference observes an expired storage generation", .marker = "loan&" },
    });
    const relocate = setup ++ "\n" ++
        \\    second ::= raw_pointer#(.t: UIntNative)(.address = owner&.data.address + size_of(.type = UIntNative)).raw
        \\    one: ?UIntNative = ..some(.value = 1)
        \\    target ::= trusted_establish_allocation_slot#(.t: UIntNative)(
        \\        .allocation = owner, .slot = second, .anchor = owner&.anchor, .index = one
        \\    ).reference
        \\    trusted_opaque_relocate#(.t: UIntNative)(.source = selected, .destination = target)
    ;
    const extract =
        \\    moved ::= trusted_establish_allocation_slot#(.t: UIntNative)(
        \\        .allocation = owner, .slot = second, .anchor = owner&.anchor, .index = one
        \\    ).reference
        \\    value = trusted_opaque_move_out#(.t: UIntNative, .storage_type: Allocation)(.storage = owner, .slot = moved).result
    ;
    _ = try environment.check(.{
        .name = "typed_heap_relocate",
        .files = &.{.{ .path = "main.rg", .code = relocate ++ "\n" ++ extract ++ "\n" ++ caller }},
    });
    inline for (.{ "selected", "target" }) |slot| {
        _ = try environment.check(.{
            .name = "typed_heap_reuse_" ++ slot,
            .files = &.{.{ .path = "main.rg", .code = relocate ++ "\n    value = trusted_opaque_move_out#(.t: UIntNative, .storage_type: Allocation)(.storage = owner, .slot = " ++ slot ++ ").result\n" ++ caller }},
            .diagnostic = .{ .message = "opaque transfer requires an available slot selection" },
        });
    }
    const repeat =
        \\    again ::= trusted_opaque_move_out#(.t: UIntNative, .storage_type: Allocation)(.storage = owner, .slot = selected).result
    ;
    _ = try environment.check(.{
        .name = "typed_heap_repeated_extraction",
        .files = &.{.{ .path = "main.rg", .code = transfer ++ "\n" ++ repeat ++ "\n" ++ caller }},
        .diagnostic = .{ .message = "opaque transfer requires an available slot selection" },
    });
    const first = "    first ::= trusted_opaque_move_out#(.t: UIntNative, .storage_type: Allocation)(.storage = owner, .slot = selected).result\n";
    inline for (.{
        .{ "field", "saved ::= Holder(selected)", "saved.view" },
        .{ "local", "saved ::= selected", "saved" },
        .{ "chain", "holder ::= Holder(selected)\n    alias ::= holder.view\n    saved ::= alias", "saved" },
    }) |route| {
        const saved = "Holder := (.view: $&UIntNative)\n" ++ setup ++ "\n    " ++ route[1] ++ "\n";
        const read = "    value = trusted_opaque_move_out#(.t: UIntNative, .storage_type: Allocation)(.storage = owner, .slot = " ++ route[2] ++ ").result\n";
        _ = try environment.check(.{
            .name = "typed_heap_extract_" ++ route[0],
            .files = &.{.{ .path = "main.rg", .code = saved ++ read ++ caller }},
        });
        _ = try environment.check(.{
            .name = "typed_heap_repeat_" ++ route[0],
            .files = &.{.{ .path = "main.rg", .code = saved ++ first ++ read ++ caller }},
            .diagnostic = .{ .message = "opaque transfer requires an available slot selection", .marker = "value = trusted_opaque_move_out" },
        });
    }
}

test "compositional array growth returns replacement backing through a borrowed owner" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const setup =
        \\append := (
        \\    .destination: $&DynamicArray#(UIntNative),
        \\    .count: UIntNative,
        \\    .allocator: Virtual#(Allocator)
        \\) -> (.result: Errable#(Void, (..out_of_memory))) {
        \\    index :: UIntNative = 0
        \\    while index < count {
        \\        push(destination, .value = index, .allocator = allocator)!
        \\        index = index + 1
        \\    }
        \\    result = ..ok Void()
        \\}
        \\
        \\main := () -> (.status_code: Int32 = 0) {
        \\    ffi ::= ForeignFunctionInterface()
        \\    heap :: CAllocator = (.ffi = $&ffi)
        \\    allocator ::= Virtual#(Allocator)($&heap)
        \\    attempt ::= DynamicArray#(UIntNative)(.allocator = allocator, .capacity = 1)
        \\    match attempt {
        \\        ..error _ { abort }
        \\        ..ok ~owner {
        \\
    ;
    const growth =
        \\            match append(.destination = $&owner, .count = 32, .allocator = allocator) {
        \\                ..error _ { abort }
        \\                ..ok _ {}
        \\            }
        \\
    ;
    const source = setup ++ growth ++
        \\            i :: UIntNative = 32
        \\            count ::= length(.self = &owner)
        \\            if count != 32 { abort }
        \\            while i > 0 {
        \\                i = i - 1
        \\                match pop(.self = $&owner) {
        \\                    ..error _ { abort }
        \\                    ..ok item { if item != i { abort } }
        \\                }
        \\            }
        \\        }
        \\    }
        \\}
    ;
    try std.testing.expectEqual(@as(i128, 0), try environment.execute(.{
        .name = "array_grow_through_parameter",
        .files = &.{.{ .path = "main.rg", .code = source }},
    }, .{}));

    // Both reads select index zero. Only the observation made after
    // returning from the loop belongs to the replacement backing.
    const save = setup ++
        \\            match push($&owner, .value = 1, .allocator = allocator) {
        \\                ..error _ { abort }
        \\                ..ok _ {}
        \\            }
        \\            match get_reference(&owner, .index = 0) {
        \\                ..error _ { abort }
        \\                ..ok saved {
        \\
    ;
    const refresh =
        \\                    match get_reference(&owner, .index = 0) {
        \\                        ..error _ { abort }
        \\                        ..ok fresh {
        \\
    ;
    const finish =
        \\                        }
        \\                    }
        \\                }
        \\            }
        \\        }
        \\    }
        \\}
    ;
    const saved = refresh ++ "if saved& != 1 { abort }\n" ++ finish;
    const fresh = refresh ++ "if fresh& != 1 { abort }\n" ++ finish;
    try std.testing.expectEqual(@as(i128, 0), try environment.execute(.{
        .name = "array_grow_through_parameter_unchanged",
        .files = &.{.{ .path = "main.rg", .code = save ++ saved }},
    }, .{}));
    try std.testing.expectEqual(@as(i128, 0), try environment.execute(.{
        .name = "array_grow_through_parameter_refresh",
        .files = &.{.{ .path = "main.rg", .code = save ++ growth ++ fresh }},
    }, .{}));
    // Distinct growth paths can retire the allocation or renew the
    // observed version. Both failures belong to the same saved read.
    for ([_][]const u8{
        "reference observes an expired storage generation",
        "reference requires live backing storage",
    }) |message| {
        _ = try environment.check(.{
            .name = "array_grow_through_parameter_stale",
            .files = &.{.{ .path = "main.rg", .code = save ++ growth ++ saved }},
            .diagnostic = .{ .message = message, .marker = "saved& != 1", .exact = true },
        });
    }
}

test "compositional array growth transfers backing through repeated calls and preserves all elements" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const source =
        \\main := () -> (.status_code: Int32 = 0) {
        \\    ffi ::= ForeignFunctionInterface()
        \\    heap :: CAllocator = (.ffi = $&ffi)
        \\    allocator ::= Virtual#(Allocator)($&heap)
        \\    attempt ::= DynamicArray#(UIntNative)(.allocator = allocator, .capacity = 1)
        \\    match attempt {
        \\        ..error _ { abort }
        \\        ..ok ~owner {
        \\            i :: UIntNative = 0
        \\            while i < 32 {
        \\                match push($&owner, .value = i, .allocator = allocator) {
        \\                    ..error _ { abort }
        \\                    ..ok _ {}
        \\                }
        \\                i = i + 1
        \\            }
        \\            count ::= length(.self = &owner)
        \\            if count != 32 { abort }
        \\            while i > 0 {
        \\                i = i - 1
        \\                match pop(.self = $&owner) {
        \\                    ..error _ { abort }
        \\                    ..ok item { if item != i { abort } }
        \\                }
        \\            }
        \\        }
        \\    }
        \\}
    ;
    try std.testing.expectEqual(@as(i128, 0), try environment.execute(.{
        .name = "array_grow_and_pop",
        .files = &.{.{ .path = "main.rg", .code = source }},
    }, .{}));
}

test "compositional array acquisition and cleanup close over both allocation outcomes" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    _ = try environment.check(.{
        .name = "array_acquisition_loop",
        .files = &.{.{ .path = "main.rg", .code =
        \\main := () -> () {
        \\    ffi ::= ForeignFunctionInterface()
        \\    heap :: CAllocator = (.ffi = $&ffi)
        \\    allocator ::= Virtual#(Allocator)($&heap)
        \\    i :: UIntNative = 0
        \\    while i < 10000 {
        \\        attempt ::= DynamicArray#(UIntNative)(.allocator = allocator, .capacity = 4)
        \\        match attempt {
        \\            ..error _ {}
        \\            ..ok ~owner {}
        \\        }
        \\        i = i + 1
        \\    }
        \\}
        }},
    });
}

test "compositional moves consume by-value argument slots exactly once" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\sink := (.item: UIntNative) -> () {}
        \\consume := (.value: UIntNative) -> () {
        \\    copy ::= ~value
    ;
    const suffix =
        \\}
        \\main := () -> () { consume(.value = 1) }
    ;
    _ = try environment.check(.{
        .name = "move_argument_forward",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n    sink(.item = ~copy)\n" ++ suffix }},
    });
    _ = try environment.check(.{
        .name = "move_argument_again",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n    sink(.item = ~value)\n" ++ suffix }},
        .diagnostic = .{ .message = "cannot move a value from an empty slot" },
    });
    _ = try environment.check(.{
        .name = "read_consumed_argument",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n    sink(.item = value)\n" ++ suffix }},
        .diagnostic = .{ .message = "cannot read an uninitialized value" },
    });
}

test "compositional result projections evaluate selected arguments under lexical assumptions" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\main := () -> () {
        \\    value :: UIntNative = 1
        \\    assume value
    ;
    const suffix =
        \\    if source == integer_limits(.value = value).maximum { abort }
        \\}
    ;
    _ = try environment.check(.{
        .name = "project_numeric_limits",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n    source ::= value\n" ++ suffix }},
    });
    _ = try environment.check(.{
        .name = "project_limits_after_move",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n    source ::= ~value\n" ++ suffix }},
        .diagnostic = .{ .message = "cannot read an uninitialized value" },
    });
}

test "compositional replacement transports the new field observation inline and across a call" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\Item := (.ptr: &Int32)
        \\implement Deinit#(Item) (.deinit = (.self: $&Item) -> () {})
        \\Pair := (.left: Item, .right: Item)
        \\renew := (.self: $&Pair, .fresh: &Int32) -> () {
        \\    current ::= $&self&.left
        \\    deinit(.self = current)
        \\    current&= (.ptr = fresh)
        \\}
        \\implement Deinit#(Pair) (.deinit = (.self: $&Pair) -> () {
        \\    next :: Int32 = 42
    ;
    const suffix =
        \\    if self&.left.ptr& != 42 { abort }
        \\    deinit(.self = $&self&.left)
        \\    deinit(.self = $&self&.right)
        \\})
        \\main := () -> (.status_code: Int32 = 0) {
        \\    old :: Int32 = 1
        \\    pair: Pair = (.left = (.ptr = &old), .right = (.ptr = &old))
        \\}
    ;
    inline for (.{
        .{ "direct", "    current ::= $&self&.left\n    deinit(.self = current)\n    current&= (.ptr = &next)" },
        .{ "call", "    renew(.self = self, .fresh = &next)" },
    }) |case| {
        const code = prefix ++ "\n" ++ case[1] ++ "\n";
        try std.testing.expectEqual(@as(i128, 0), try environment.execute(.{
            .name = "retarget_" ++ case[0],
            .files = &.{.{ .path = "main.rg", .code = code ++ suffix }},
        }, .{}));
        _ = try environment.check(.{
            .name = "retarget_stale_" ++ case[0],
            .files = &.{.{ .path = "main.rg", .code = code ++ "    other :: Int32\n    relocate(.source = $&next, .destination = $&other)\n" ++ suffix }},
            .diagnostic = .{ .message = "reference observes an expired storage generation" },
        });
    }
}

test "compositional replacement moves nested custody and observations together" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\Leaf := (.ptr: &Int32, .digit: Int32)
        \\implement Deinit#(Leaf) (.deinit = (.self: $&Leaf) -> () {})
        \\Item := (.child: Leaf)
        \\implement Deinit#(Item) (.deinit = (.self: $&Item) -> () {
        \\    deinit(.self = $&self&.child)
        \\})
        \\Pair := (.left: Item, .right: Item)
        \\renew := (.self: $&Pair, .fresh: &Int32) -> () {
        \\    current ::= $&self&.left
        \\    deinit(.self = current)
        \\    current&= (.child = (.ptr = fresh, .digit = 42))
        \\}
        \\implement Deinit#(Pair) (.deinit = (.self: $&Pair) -> () {
        \\    next :: Int32 = 42
        \\    previous ::= &self&.left.child
        \\    renew(.self = self, .fresh = &next)
        \\    i :: Int32 = 0
        \\    while i < 3 {
        \\        renew(.self = self, .fresh = &next)
        \\        i = i + 1
        \\    }
    ;
    const suffix =
        \\    if self&.left.child.ptr& != 42 { abort }
        \\    if self&.right.child.ptr& != 1 { abort }
        \\    deinit(.self = $&self&.left)
        \\    deinit(.self = $&self&.right)
        \\})
        \\main := () -> (.status_code: Int32 = 0) {
        \\    old :: Int32 = 1
        \\    pair: Pair = (.left = (.child = (.ptr = &old, .digit = 1)), .right = (.child = (.ptr = &old, .digit = 1)))
        \\}
    ;
    try std.testing.expectEqual(@as(i128, 0), try environment.execute(.{
        .name = "nested_owner_transfer",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n" ++ suffix }},
    }, .{}));
    _ = try environment.check(.{
        .name = "nested_previous_generation",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n    stale ::= previous&.digit\n" ++ suffix }},
        .diagnostic = .{ .message = "reference observes an expired storage generation" },
    });
    _ = try environment.check(.{
        .name = "nested_owner_expired",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n    other :: Int32\n    relocate($&next, $&other)\n" ++ suffix }},
        .diagnostic = .{ .message = "reference observes an expired storage generation" },
    });
}

test "compositional replacement renews only the selected field observation" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\Item := (.digit: Int32)
        \\implement Deinit#(Item) (.deinit = (.self: $&Item) -> () {})
        \\Pair := (.left: Item, .right: Item)
        \\renew := (.self: $&Pair) -> () {
        \\    current ::= $&self&.left
        \\    deinit(.self = current)
        \\    current&= (.digit = 42)
        \\    if current&.digit != 42 { abort }
        \\}
        \\implement Deinit#(Pair) (.deinit = (.self: $&Pair) -> () {
        \\    old ::= &self&.left
        \\    child ::= &self&.left.digit
        \\    other ::= &self&.right
        \\    i :: Int32 = 0
        \\    while i < 10 {
        \\        renew(.self = self)
        \\        i = i + 1
        \\    }
    ;
    const suffix =
        \\    if other&.digit != 2 { abort }
        \\    deinit(.self = $&self&.left)
        \\    deinit(.self = $&self&.right)
        \\})
        \\main := () -> (.status_code: Int32 = 0) {
        \\    pair: Pair = (.left = (.digit = 4), .right = (.digit = 2))
        \\}
    ;
    try std.testing.expectEqual(@as(i128, 0), try environment.execute(.{
        .name = "renew_selected_field",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n" ++ suffix }},
    }, .{}));
    inline for (.{ .{ "owner", "old&.digit" }, .{ "child", "child&" } }) |case| {
        _ = try environment.check(.{
            .name = "renew_expired_" ++ case[0],
            .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n    stale ::= " ++ case[1] ++ "\n" ++ suffix }},
            .diagnostic = .{ .message = "reference observes an expired storage generation" },
        });
    }
}

test "compositional copies retain the version observed by their immediate source" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const vacant =
        \\Item := (.digit: Int32)
        \\implement Deinit#(Item) (.deinit = (.self: $&Item) -> () {})
        \\Pair := (.left: Item, .right: Item)
        \\implement Deinit#(Pair) (.deinit = (.self: $&Pair) -> () {
        \\    current ::= $&self&.left
        \\    borrowed ::= current
        \\    writer ::= borrowed
        \\    deinit(.self = writer)
    ;
    const prefix = vacant ++ "\n    writer&= (.digit = 42)";
    const suffix =
        \\    observed ::= after&.digit
        \\    deinit(.self = writer)
        \\    deinit(.self = $&self&.right)
        \\})
        \\main := () -> (.status_code: Int32 = 0) {
        \\    pair: Pair = (.left = (.digit = 4), .right = (.digit = 2))
        \\}
    ;
    try std.testing.expectEqual(@as(i128, 0), try environment.execute(.{
        .name = "copy_renewed_writer",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n    after ::= writer\n" ++ suffix }},
    }, .{}));
    _ = try environment.check(.{
        .name = "stale_writer_cannot_fill_vacancy",
        .files = &.{.{ .path = "main.rg", .code = vacant ++ "\n    borrowed&= (.digit = 42)\n    after ::= borrowed\n" ++ suffix }},
        .diagnostic = .{ .message = "reference observes an expired storage generation", .marker = "borrowed&=" },
    });
    inline for (.{ "current", "borrowed" }) |source| {
        _ = try environment.check(.{
            .name = "copy_expired_" ++ source,
            .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n    after ::= " ++ source ++ "\n" ++ suffix }},
            .diagnostic = .{ .message = "reference observes an expired storage generation" },
        });
    }
}

test "compositional restrictions retain both generations across forwarding calls" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    inline for (.{ "depend_on", "restrict_reference" }, .{ "value", "input" }, .{ "result", "reference" }) |primitive, argument, output| {
        const prefix =
            \\forward := (.input: &Int32) -> (.result: &Int32) { result = input }
            \\read := (.input: &Int32) -> (.result: Int32) { result = input& }
            \\attach := (.value: &Int32, .anchor: &Int32) -> (.result: &Int32) {
        ++ "\n    result = " ++ primitive ++ "#(.t: &Int32)(." ++ argument ++ " = value, .on = erase_reference#(.t: Int32)(.base = anchor).reference)." ++ output ++ "\n" ++
            \\}
            \\main := () -> (.status_code: Int32) {
            \\    source :: Int32 = 42
            \\    anchor :: Int32 = 7
            \\    attached ::= attach(&source, &anchor)
            \\    borrowed ::= forward(attached)
        ;
        const read = "\n    status_code = read(borrowed)\n";
        inline for (.{ "source", "anchor" }) |expired| {
            const move = "\n    destination :: Int32\n    relocate($&" ++ expired ++ ", $&destination)\n";
            try std.testing.expectEqual(@as(i128, 42), try environment.execute(.{
                .name = primitive ++ "_after_read_" ++ expired,
                .files = &.{.{ .path = "main.rg", .code = prefix ++ read ++ move ++ "}" }},
            }, .{}));
            _ = try environment.check(.{
                .name = primitive ++ "_before_read_" ++ expired,
                .files = &.{.{ .path = "main.rg", .code = prefix ++ move ++ read ++ "}" }},
                .diagnostic = .{ .message = "reference observes an expired storage generation" },
            });
        }
    }
}

test "compositional comparisons sequence calls and reads before branching" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\take := (.a: $&Int32, .b: $&Int32) -> (.n: Int32) {
        \\    relocate(.source = a, .destination = b)
        \\    n = 42
        \\}
        \\main := () -> (.status_code: Int32 = 0) {
        \\    a :: Int32 = 42
        \\    b :: Int32
        \\    saved ::= &a
    ;
    const call = "take(.a = $&a, .b = $&b)";
    const end = " { abort }\n}";
    try std.testing.expectEqual(@as(i128, 0), try environment.execute(.{
        .name = "read_before_transfer",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\nif saved& != " ++ call ++ end }},
    }, .{}));
    _ = try environment.check(.{
        .name = "read_after_transfer",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\nif " ++ call ++ " != saved&" ++ end }},
        .diagnostic = .{ .message = "reference observes an expired storage generation", .marker = "& {" },
    });
}

test "compositional opaque slot access tracks array growth and reuse" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\main := () -> (.status_code: Int32 = 0) {
        \\    ffi ::= ForeignFunctionInterface()
        \\    heap :: CAllocator = (.ffi = $&ffi)
        \\    allocator ::= Virtual#(Allocator)($&heap)
        \\    attempt ::= DynamicArray#(UIntNative)(.allocator = allocator, .capacity = 1)
        \\    match attempt {
        \\        ..error _ { abort }
        \\        ..ok ~owner {
        \\            match push($&owner, .value = 1, .allocator = allocator) {
        \\                ..error _ { abort }
        \\                ..ok _ {}
        \\            }
        \\            match get_reference(&owner, .index = 0) {
        \\                ..error _ { abort }
        \\                ..ok saved {
    ;
    const end =
        \\                }
        \\            }
        \\        }
        \\    }
        \\}
    ;
    const suffix = "if saved& != 1 { abort }\n" ++ end;
    try std.testing.expectEqual(@as(i128, 0), try environment.execute(.{
        .name = "live_element",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n" ++ suffix }},
    }, .{}));
    const helpers =
        \\read := (.p: &UIntNative) -> (.n: UIntNative) { n = p& }
        \\forward := (.p: &UIntNative) -> (.n: UIntNative) { n = read(.p = p) }
    ;
    const check = "if forward(.p = saved) != 1 { abort }";
    const reserve = "match ensure_capacity(.self = $&owner, .capacity = ";
    try std.testing.expectEqual(@as(i128, 0), try environment.execute(.{
        .name = "failed_growth_keeps_element",
        .files = &.{.{ .path = "main.rg", .code = helpers ++ "\n" ++ prefix ++ "\n" ++ reserve ++
            "integer_limits(.value = size_of(.type = UIntNative)).maximum, .allocator = allocator) {\n" ++
            "..ok _ { abort } ..error _ { " ++ check ++ " } }\n" ++ end }},
    }, .{}));
    _ = try environment.check(.{
        .name = "forward_expired_element",
        .files = &.{.{ .path = "main.rg", .code = helpers ++ "\n" ++ prefix ++ "\n" ++ reserve ++
            "1000, .allocator = allocator) { ..error _ { abort } ..ok _ { " ++ check ++ " } }\n" ++ end }},
        .diagnostic = .{ .message = "reference requires live backing storage", .marker = "& }" },
    });
    const replace = "match replace(.self = $&owner, .index = 0, .value = 2, .allocator = allocator)";
    const success = " { ..error _ { abort } ..ok _ {} }";
    try std.testing.expectEqual(@as(i128, 0), try environment.execute(.{
        .name = "failed_replacement_keeps_element",
        .files = &.{.{ .path = "main.rg", .code = prefix ++
            "\nmatch replace(.self = $&owner, .index = 1, .value = 2, .allocator = allocator) { ..ok _ { abort } ..error _ {} }\n" ++ suffix }},
    }, .{}));
    try std.testing.expectEqual(@as(i128, 0), try environment.execute(.{
        .name = "fresh_replacement_element",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n" ++ replace ++ success ++
            "\nmatch get_reference(&owner, .index = 0) { ..error _ { abort } ..ok updated { if updated& != 2 { abort } } }\n" ++ end }},
    }, .{}));
    inline for (.{
        .{ "replaced_element", replace ++ success, "reference observes an expired storage generation" },
        .{ "grown_element", "match ensure_capacity(.self = $&owner, .capacity = 1000, .allocator = allocator) { ..error _ { abort } ..ok _ {} }", "reference requires live backing storage" },
        .{ "reused_element", "match pop(.self = $&owner) { ..error _ { abort } ..ok _ {} }\n push_assume_capacity($&owner, .value = 2)", "reference observes an expired storage generation" },
    }) |case| {
        _ = try environment.check(.{
            .name = case[0],
            .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n" ++ case[1] ++ "\n" ++ suffix }},
            .diagnostic = .{ .message = case[2], .marker = "saved&" },
        });
    }
}

test "compositional array view transports an opaque element without reading it" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const source =
        \\main := () -> (.status_code: Int32 = 0) {
        \\    ffi ::= ForeignFunctionInterface()
        \\    heap :: CAllocator = (.ffi = $&ffi)
        \\    allocator ::= Virtual#(Allocator)($&heap)
        \\    attempt ::= DynamicArray#(UIntNative)(.allocator = allocator, .capacity = 1)
        \\    match attempt {
        \\        ..error _ { abort }
        \\        ..ok ~owner {
        \\            push_assume_capacity($&owner, .value = 7)
        \\            borrowed ::= view(&owner)
        \\            base ::= data(&borrowed).pointer
        \\            next ::= trusted_reference_offset#(.t: UIntNative)(.base = base, .elements = 0).reference
        \\        }
        \\    }
        \\}
    ;
    try std.testing.expectEqual(@as(i128, 0), try environment.execute(.{
        .name = "array_view_transport",
        .files = &.{.{ .path = "main.rg", .code = source }},
    }, .{}));
}

test "compositional match evaluates a borrowed choice once and retains its snapshot" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\select := (.source: &Int32, .present: Bool, .count: $&Int32) -> (.result: ?&Int32) {
        \\    count&= count& + 1
        \\    if present { result = ..some(.value = source) } else { result = ..none }
        \\}
        \\main := () -> (.status_code: Int32 = 0) {
        \\    source :: Int32 = 42
        \\    count :: Int32 = 0
    ;
    const arms =
        \\        ..none { status_code = count }
        \\        ..some item {
    ;
    const suffix =
        \\            status_code = item.value& + count
        \\        }
        \\    }
        \\}
    ;
    inline for (.{ "true", "false" }, .{ 43, 1 }) |present, expected| {
        const expression = "select(&source, " ++ present ++ ", $&count)";
        inline for (.{ "\n    match " ++ expression, "\n    saved ::= " ++ expression ++ "\n    match saved" }, .{ "direct", "saved" }) |capture, mode| {
            const start = prefix ++ capture ++ " {\n" ++ arms ++ "\n";
            try std.testing.expectEqual(@as(i128, expected), try environment.execute(.{
                .name = "match_" ++ mode ++ present,
                .files = &.{.{ .path = "main.rg", .code = start ++ suffix }},
            }, .{}));
            if (expected == 43) {
                _ = try environment.check(.{
                    .name = "match_expired_" ++ mode,
                    .files = &.{.{ .path = "main.rg", .code = start ++ "destination :: Int32\nrelocate($&source, $&destination)\n" ++ suffix }},
                    .diagnostic = .{ .message = "reference observes an expired storage generation" },
                });
            }
        }
    }
}

test "compositional by-value field match keeps the selected observation across return" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\Box := (.item: ?&Int32)
        \\select := (.box: &Box) -> (.result: &Int32) {
        \\    match box&.item {
        \\        ..none { abort }
        \\        ..some item { result = item.value }
        \\    }
        \\}
        \\main := () -> (.status_code: Int32 = 0) {
        \\    source :: Int32 = 42
        \\    box: Box = (.item = ..some(.value = &source))
        \\    borrowed ::= select(&box)
    ;
    const read = "\n    status_code = borrowed&\n}";
    try std.testing.expectEqual(@as(i128, 42), try environment.execute(.{
        .name = "match_field_reference",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ read }},
    }, .{}));
    const retire = "\n    destination :: Int32\n    relocate($&source, $&destination)";
    _ = try environment.check(.{
        .name = "match_field_expired",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ retire ++ read }},
        .diagnostic = .{ .message = "reference observes an expired storage generation" },
    });
}

test "compositional offsets preserve an expired observation without inheriting access" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\offset := (.base: &Int32) -> (.pointer: &Int32) {
        \\    pointer = trusted_reference_offset#(.t: Int32)(.base = base, .elements = 0).reference
        \\}
        \\main := () -> () {
        \\    source :: Int32 = 42
        \\    first ::= offset(&source)
        \\    second ::= offset(first)
    ;
    _ = try environment.check(.{
        .name = "offset_chain",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n}" }},
    });
    const read = "\n    read ::= second&\n}";
    _ = try environment.check(.{
        .name = "offset_access",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ read }},
        .diagnostic = .{ .message = "without a distinct storage target" },
    });
    _ = try environment.check(.{
        .name = "offset_expired",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n    destination :: Int32\n    relocate($&source, $&destination)" ++ read }},
        .diagnostic = .{ .message = "reference observes an expired storage generation" },
    });
}

test "compositional Virtual relocation requires the declared transition" {
    const allocator = std.testing.allocator;
    var environment = try Environment.init(allocator, std.testing.io);
    defer environment.deinit();
    for ([_][]const u8{
        "174X_virtual_relocates_missing",
        "181X_virtual_relocates_conditional_body",
    }) |fixture| {
        const path = try std.fs.path.join(allocator, &.{ "tests/feature_tests/polymorphism", fixture });
        defer allocator.free(path);
        _ = try environment.checkModule(allocator, path, .{
            .message = "Virtual implementation cannot prove relocates(destination, source)",
            .marker = "Virtual#(Mover)(&manager)",
        });
    }
    const prefix =
        \\Mover#(.Participant: Type): Contract = (
        \\    .transfer: (.self: &Participant, .source: $&Resource, .destination: $&Resource) -> ()
        \\    where relocates(destination, source)
        \\)
        \\Manager := (.unused: Int32)
        \\Resource := (.value: Int32)
        \\implement Deinit#(Resource) (.deinit = (.self: $&Resource) -> () {})
        \\implement Mover#(Manager) (.transfer = run_transfer)
        \\main := () -> () {
        \\    manager ::= Manager(0)
        \\    mover ::= Virtual#(Mover)(&manager)
        \\}
        \\run_transfer := (.self: &Manager, .source: $&Resource, .destination: $&Resource) -> () {
    ;
    _ = try environment.check(.{
        .name = "virtual_transfer",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ " relocate(source, destination) }" }},
    });
    _ = try environment.check(.{
        .name = "virtual_missing_transfer",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ " }" }},
        .diagnostic = .{ .message = "Virtual implementation cannot prove relocates(destination, source)" },
    });
    _ = try environment.check(.{
        .name = "virtual_reversed_transfer",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ " relocate(destination, source) }" }},
        .diagnostic = .{ .message = "Virtual implementation cannot prove relocates(destination, source)" },
    });
}

test "compositional Virtual invalidation survives an empty implementation" {
    const allocator = std.testing.allocator;
    var environment = try Environment.init(allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\Editor#(.Participant: Type): Contract = (
        \\    .edit: (.self: &Participant, .target: $&Int32) -> () where invalidates(target)
        \\)
        \\Cell := (.unused: Int32)
        \\implement Editor#(Cell) (.edit = edit_cell)
        \\edit_cell := (.self: &Cell, .target: $&Int32) -> () {}
        \\main := () -> () {
        \\    cell ::= Cell(0)
        \\    editor ::= Virtual#(Editor)(&cell)
        \\    target :: Int32 = 41
        \\    previous ::= &target
        \\    edit(&editor, $&target)
        \\
    ;
    _ = try environment.check(.{
        .name = "virtual_fresh_after_edit",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "    if target != 41 { abort }\n}" }},
    });
    _ = try environment.check(.{
        .name = "virtual_stale_after_edit",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "    if previous&!= 41 { abort }\n}" }},
        .diagnostic = .{ .message = "reference observes an expired storage generation" },
    });
}

test "compositional isolated entry checks module authority through calls and cleanup" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\Callback() -> (.result: CInt): CFunctionPointer(.isolated = true)
        \\number :: CInt = 42
        \\constant: CInt = 7
        \\Item := (.field: CInt)
        \\implement Deinit#(Item) (.deinit = (.self: $&Item) -> () { number = 0 })
        \\helper := () -> (.result: CInt) { result = number }
    ;
    const main =
        \\main := () -> () {
        \\    ordinary ::= helper()
        \\    callback ::= Callback(.function = worker)
        \\}
    ;
    const worker = prefix ++ "\nworker := () -> (.result: CInt): CFunction {\n";
    _ = try environment.check(.{
        .name = "isolated_constant",
        .files = &.{.{ .path = "main.rg", .code = worker ++ "    result = constant\n}\n" ++ main }},
    });
    _ = try environment.check(.{
        .name = "isolated_shared_helper",
        .files = &.{.{ .path = "main.rg", .code = worker ++ "    result = helper()\n}\n" ++ main }},
        .diagnostic = .{ .message = "isolated callback cannot read mutable global storage 'number'" },
    });
    _ = try environment.check(.{
        .name = "isolated_cleanup",
        .files = &.{.{ .path = "main.rg", .code = worker ++ "    item ::= Item(7)\n    result = constant\n}\n" ++ main }},
        .diagnostic = .{ .message = "isolated callback cannot write mutable global storage 'number'" },
    });
    _ = try environment.check(.{
        .name = "isolated_foreign_access_bound",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n" ++
            \\_absolute(.value: CInt) -> (.result: CInt): CFunction(.symbol = "abs") where { no_access() }
            \\worker := () -> (.result: CInt): CFunction {
            \\    storage ::= ForeignFunctionInterface()
            \\    result = _absolute(.value = 7, .ffi = $&storage)
            \\}
        ++ "\n" ++ main }},
        .diagnostic = .{ .message = "isolated callback cannot access foreign or unresolved functions" },
    });
}

test "compositional module scalar updates preserve destructor execution and RHS obligations" {
    const allocator = std.testing.allocator;
    var environment = try Environment.init(allocator, std.testing.io);
    defer environment.deinit();
    const result = try environment.execute(.{
        .name = "module_drop_count",
        .files = &.{.{ .path = "main.rg", .code =
        \\count :: Int32 = 0
        \\Resource := (.value: Int32)
        \\implement Deinit#(Resource) (
        \\    .deinit = (.self: $&Resource) -> () { count = count + 1 }
        \\)
        \\main := () -> (.status_code: Int32 = 0) {
        \\    {
        \\        first ::= Resource(1)
        \\        second ::= Resource(2)
        \\        deinit($&first)
        \\    }
        \\    if count != 2 { status_code = 1 }
        \\}
        }},
    }, .{});
    try std.testing.expectEqual(0, result);
    _ = try environment.check(.{
        .name = "module_uninitialized_rhs",
        .files = &.{.{ .path = "main.rg", .code =
        \\count :: Int32 = 0
        \\Resource := (.value: Int32)
        \\implement Deinit#(Resource) (.deinit = (.self: $&Resource) -> () {})
        \\main := () -> () {
        \\    missing ::= Resource(7)
        \\    deinit($&missing)
        \\    count = count + missing.value
        \\}
        }},
        .diagnostic = .{ .message = "cannot read an uninitialized value" },
    });
}

test "compositional cleanup follows custody when a helper refills its first source" {
    const allocator = std.testing.allocator;
    var environment = try Environment.init(allocator, std.testing.io);
    defer environment.deinit();
    try std.testing.expectEqual(@as(i128, 0), try environment.execute(.{
        .name = "owner_chain",
        .files = &.{.{ .path = "main.rg", .code =
        \\Resource := (.value: Int32)
        \\drops :: Int32 = 0
        \\implement Deinit#(Resource) (
        \\    .deinit = (.self: $&Resource) -> () {
        \\        drops = drops + self&.value
        \\    }
        \\)
        \\pair := (.a: $&Resource, .b: $&Resource, .c: $&Resource, .d: $&Resource) -> () {
        \\    relocate(a, b)
        \\    relocate(c, d)
        \\}
        \\main := () -> (.status_code: Int32 = 0) {
        \\    {
        \\        a ::= Resource(1)
        \\        b ::= Resource(10)
        \\        c ::= Resource(100)
        \\        deinit($&b)
        \\        pair($&a, $&b, $&c, $&a)
        \\        if a.value != 100 { status_code = 1 }
        \\        if b.value != 1 { status_code = 2 }
        \\    }
        \\    if drops != 111 { status_code = 3 }
        \\}
        }},
    }, .{}));
}

test "compositional owner views preserve independent permissions and cleanup" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\Resource := (.number: Int32)
        \\drops :: Int32 = 0
        \\implement Deinit#(Resource) (
        \\    .deinit = (.self: $&Resource) -> () { drops = drops + self&.number }
        \\)
        \\inspect := (.source: &Resource) -> (.n: Int32) { n = source&.number }
        \\update := (.destination: $&Resource) -> () { destination&.number = 42 }
    ;
    inline for (.{ true, false }) |read_first| {
        const signature = if (read_first) ".source: &Resource, .target: $&Resource" else ".target: $&Resource, .source: &Resource";
        const actuals = if (read_first) "&item, $&item" else "$&item, &item";
        const code = prefix ++ "\nuse_views := (" ++ signature ++ ") -> () {\n" ++
            \\    if source&.number == 7 { update(target) }
            \\}
            \\main := () -> (.status_code: Int32) {
            \\    {
            \\        item :: Resource = (.number = 7)
        ++ "\n        use_views(" ++ actuals ++ ")\n" ++
            \\        observed ::= inspect(&item)
            \\    }
            \\    status_code = drops
            \\}
        ;
        try std.testing.expectEqual(@as(i128, 42), try environment.execute(.{
            .name = if (read_first) "read_view_first" else "write_view_first",
            .files = &.{.{ .path = "main.rg", .code = code }},
        }, .{}));
    }
    try std.testing.expectEqual(@as(i128, 7), try environment.execute(.{
        .name = "constant_owner_cleanup",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n" ++
            \\main := () -> (.status_code: Int32) {
            \\    {
            \\        item: Resource = (.number = 7)
            \\        observed ::= inspect(&item)
            \\    }
            \\    status_code = drops
            \\}
        }},
    }, .{}));
}

test "compositional saved borrows retain their own generations across an owner transfer" {
    const allocator = std.testing.allocator;
    var environment = try Environment.init(allocator, std.testing.io);
    defer environment.deinit();
    var status: i128 = undefined;
    _ = try environment.inspectModule(allocator, "tests/feature_tests/polymorphism/178_virtual_relocates_aliases", null, .{ .limits = .{}, .result = &status }, null);
    try std.testing.expectEqual(@as(i128, 0), status);
    _ = try environment.checkModule(allocator, "tests/feature_tests/polymorphism/182X_virtual_relocates_old_reference", .{
        .message = "reference observes an expired storage generation",
        .marker = "previous&",
    });
}

test "compositional field snapshots expire on both local and by-value moves" {
    const allocator = std.testing.allocator;
    var environment = try Environment.init(allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\Owner := (.number: Int32)
        \\implement Deinit#(Owner) (
        \\    .deinit = (.self: $&Owner) -> () {}
        \\)
        \\forward := (.value: Owner) -> (.result: Owner) {
        \\    result = ~value
        \\}
        \\main := () -> (.status_code: Int32 = 0) {
        \\    source ::= Owner(42)
        \\    view := &source.number
        \\    saved := view
    ;
    inline for (.{ "~source", "forward(~source)" }, 0..) |rhs, index| {
        const move = "\n    target ::= " ++ rhs;
        const read = "\n    status_code = saved&";
        try std.testing.expectEqual(@as(i128, 42), try environment.execute(.{
            .name = std.fmt.comptimePrint("read_before_move_{d}", .{index}),
            .files = &.{.{ .path = "main.rg", .code = prefix ++ read ++ move ++ "\n}" }},
        }, .{}));
        _ = try environment.check(.{
            .name = std.fmt.comptimePrint("read_after_move_{d}", .{index}),
            .files = &.{.{ .path = "main.rg", .code = prefix ++ move ++ read ++ "\n}" }},
            .diagnostic = .{ .message = "reference observes an expired storage generation", .marker = "saved&" },
        });
    }
}

test "compositional place transfer preserves child custody through helper calls" {
    const allocator = std.testing.allocator;
    var environment = try Environment.init(allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\Item := (.digit: Int32)
        \\drops :: Int32 = 0
        \\implement Deinit#(Item) (.deinit = (.self: $&Item) -> () {
        \\    drops = drops * 10 + self&.digit
        \\})
        \\Pair := (.left: Item, .right: Item)
        \\implement Deinit#(Pair) (.deinit = (.self: $&Pair) -> () {
        \\    deinit($&self&.left)
        \\    deinit($&self&.right)
        \\})
        \\Mover#(.Participant: Type): Contract = (
        \\    .dispatch : (.self: &Participant, .source: $&Pair, .destination: $&Pair) -> ()
        \\    where relocates(destination, source)
        \\)
        \\Manager := (.unused: Int32)
        \\implement Mover#(Manager) (.dispatch = _impl_dispatch_Manager)
        \\_impl_dispatch_Manager := (.self: &Manager, .source: $&Pair, .destination: $&Pair) -> () {
        \\    relocate(source, destination)
        \\}
        \\via_virtual := (.from: $&Pair, .to: $&Pair) -> () {
        \\    manager ::= Manager(0)
        \\    mover ::= Virtual#(Mover)(&manager)
        \\    dispatch(&mover, from, to)
        \\}
        \\transfer := (.from: $&Pair, .to: $&Pair) -> () { relocate(from, to) }
        \\forward := (.from: $&Pair, .to: $&Pair) -> () { transfer(from, to) }
        \\partial := (.from: $&Pair, .to: $&Pair) -> () {
        \\    deinit($&from&.left)
        \\    relocate(.source = from, .destination = to)
        \\}
        \\main := () -> (.status_code: Int32 = 0) {
        \\    if true {
        \\        a :: Pair = (.left = (.digit = 1), .right = (.digit = 2))
        \\        b :: Pair = (.left = (.digit = 3), .right = (.digit = 4))
        \\        previous := &a.left.digit
        \\        deinit($&b)
    ;
    const suffix =
        \\        if b.left.digit != 1 { abort }
        \\        if b.right.digit != 2 { abort }
        \\    }
        \\    status_code = drops
        \\}
    ;
    _ = try environment.check(.{
        .name = "pair_partial_source",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n        partial($&a, $&b)\n" ++ suffix }},
        .diagnostic = .{ .message = "relocate source is not fully initialized", .marker = "relocate(.source = from" },
    });
    inline for (.{ "relocate", "transfer", "forward", "via_virtual" }) |operation| {
        const moved = prefix ++ "\n        " ++ operation ++ "($&a, $&b)\n";
        try std.testing.expectEqual(@as(i128, 3412), try environment.execute(.{
            .name = "pair_" ++ operation,
            .files = &.{.{ .path = "main.rg", .code = moved ++ suffix }},
        }, .{}));
        _ = try environment.check(.{
            .name = "pair_stale_" ++ operation,
            .files = &.{.{ .path = "main.rg", .code = moved ++ "        if previous&!= 1 { abort }\n" ++ suffix }},
            .diagnostic = .{ .message = "reference observes an expired storage generation", .marker = "previous&" },
        });
    }
}

test "compositional cleanup projects custody after checking each normal exit" {
    const allocator = std.testing.allocator;
    var environment = try Environment.init(allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\Resource := (.value: Int32)
        \\drops :: Int32 = 0
        \\implement Deinit#(Resource) (
        \\    .deinit = (.self: $&Resource) -> () {
        \\        drops = drops * 10 + self&.value
        \\    }
        \\)
        \\route := (.swap: Bool, .a: $&Resource, .b: $&Resource, .c: $&Resource, .d: $&Resource) -> () {
    ;
    const swapped =
        \\        relocate(a, d)
        \\        relocate(b, c)
    ;
    const rest =
        \\    } else {
        \\        relocate(a, c)
        \\        relocate(b, d)
        \\    }
        \\}
        \\main := () -> (.status_code: Int32 = 0) {
        \\    {
        \\        a ::= Resource(1)
        \\        b ::= Resource(2)
        \\        c ::= Resource(3)
        \\        d ::= Resource(4)
        \\        deinit($&c)
        \\        deinit($&d)
        \\        route(true, $&a, $&b, $&c, $&d)
        \\        if c.value != 2 { status_code = 1 }
        \\        if d.value != 1 { status_code = 2 }
        \\    }
        \\    if drops != 3412 { status_code = 3 }
        \\}
    ;
    const transfers = swapped ++ "\n" ++ rest;
    const code = prefix ++ "\n    if swap {\n" ++ transfers;
    try std.testing.expectEqual(@as(i128, 0), try environment.execute(.{
        .name = "owner_route",
        .files = &.{.{ .path = "main.rg", .code = code }},
    }, .{}));
    const cycle = prefix ++ "\n    if swap {\n        relocate(a, c)\n        relocate(c, d)\n        relocate(b, c)\n" ++ rest;
    try std.testing.expectEqual(@as(i128, 0), try environment.execute(.{
        .name = "owner_vacant_intermediate",
        .files = &.{.{ .path = "main.rg", .code = cycle }},
    }, .{}));
    // Keep the control symbolic until the outer call. Each destination
    // sees a different conditional source under the same caller decision.
    const wrapper = try std.mem.replaceOwned(u8, allocator, code, "main := ()", "run := (.flag: Bool)");
    defer allocator.free(wrapper);
    const symbolic = try std.mem.replaceOwned(u8, allocator, wrapper, "route(true,", "route(flag,");
    defer allocator.free(symbolic);
    const forwarded = try std.mem.concat(allocator, u8, &.{ symbolic, "\nmain := () -> (.status_code: Int32 = 0) { status_code = run(true) }" });
    defer allocator.free(forwarded);
    try std.testing.expectEqual(@as(i128, 0), try environment.execute(.{
        .name = "owner_symbolic_route",
        .files = &.{.{ .path = "main.rg", .code = forwarded }},
    }, .{}));
    const skipped = try std.mem.replaceOwned(u8, allocator, forwarded, swapped, "        return");
    defer allocator.free(skipped);
    _ = try environment.check(.{
        .name = "owner_symbolic_skipped_destination",
        .files = &.{.{ .path = "main.rg", .code = skipped }},
        .diagnostic = .{ .message = "cannot read an uninitialized value", .marker = "value != 2" },
    });
    // The branch depends on runtime data. Its two custody permutations
    // have identical cleanup flags even before the condition is known.
    const dynamic = prefix ++ "\n    if a&.value == 1 {\n";
    try std.testing.expectEqual(@as(i128, 0), try environment.execute(.{
        .name = "owner_dynamic_route",
        .files = &.{.{ .path = "main.rg", .code = dynamic ++ transfers }},
    }, .{}));
    _ = try environment.check(.{
        .name = "owner_skipped_destination",
        .files = &.{.{ .path = "main.rg", .code = dynamic ++ "        return\n" ++ rest }},
        .diagnostic = .{ .message = "cannot read an uninitialized value", .marker = "value != 2" },
    });
}

test "compositional cleanup preserves opposite entry requirements under one caller decision" {
    const allocator = std.testing.allocator;
    var environment = try Environment.init(allocator, std.testing.io);
    defer environment.deinit();
    const code =
        \\Resource := (.digit: Int32)
        \\drops :: Int32 = 0
        \\implement Deinit#(Resource) (.deinit = (.self: $&Resource) -> () { drops = drops * 10 + self&.digit })
        \\route := (.reverse: Bool, .a: $&Resource, .b: $&Resource) -> () {
        \\    if reverse { relocate(b, a) } else { relocate(a, b) }
        \\}
        \\run := (.reverse: Bool) -> () {
        \\    a ::= Resource(1)
        \\    b ::= Resource(2)
        \\    if reverse { deinit($&a) } else { deinit($&b) }
        \\    route(reverse, $&a, $&b)
        \\}
        \\main := () -> (.status_code: Int32 = 0) {
        \\    run(true)
        \\    run(false)
        \\    if drops != 1221 { status_code = 1 }
        \\}
    ;
    try std.testing.expectEqual(@as(i128, 0), try environment.execute(.{
        .name = "owner_direction",
        .files = &.{.{ .path = "main.rg", .code = code }},
    }, .{}));
    const wrong = try std.mem.replaceOwned(u8, allocator, code, "route(reverse,", "route(false,");
    defer allocator.free(wrong);
    _ = try environment.check(.{
        .name = "owner_direction_wrong",
        .files = &.{.{ .path = "main.rg", .code = wrong }},
        .diagnostic = .{ .message = "relocate source is not fully initialized", .marker = "relocate(a, b)" },
    });
}

test "compositional conditional owner transfer separates failing paths from cleanup" {
    const allocator = std.testing.allocator;
    var environment = try Environment.init(allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\Item := (.digit: Int32)
        \\implement Deinit#(Item) (.deinit = (.self: $&Item) -> () {})
        \\choose := (.a: $&Item, .b: $&Item, .left: Bool) -> (.result: $&Item) {
        \\    if left { result = a } else { result = b }
        \\}
        \\transfer := (.from: $&Item, .to: $&Item) -> () { relocate(from, to) }
        \\run := (.flag: Bool) -> (.result: Int32) {
        \\    a ::= Item(1)
        \\    b ::= Item(2)
        \\    c ::= Item(3)
        \\    old ::= &b.digit
        \\    deinit($&b)
        \\    target ::= choose($&a, $&b, flag)
        \\    transfer($&a, target)
        \\
    ;
    const call =
        \\}
        \\main := () -> (.status_code: Int32) { status_code = run(false) }
    ;
    const read = "    result = target&.digit\n";
    try std.testing.expectEqual(@as(i128, 1), try environment.execute(.{
        .name = "selected_vacancy",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ read ++ call }},
    }, .{}));
    _ = try environment.check(.{
        .name = "selected_collision",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ read ++ "}\nmain := () -> (.status_code: Int32) { status_code = run(true) }" }},
        .diagnostic = .{ .message = "operands alias the same storage", .marker = "relocate(from, to)" },
    });
    _ = try environment.check(.{
        .name = "selected_old_observation",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "    result = old&\n" ++ call }},
        .diagnostic = .{ .message = "reference observes an expired storage generation", .marker = "old&" },
    });
    _ = try environment.check(.{
        .name = "selected_double_fill",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "    relocate($&c, target)\n" ++ read ++ call }},
        .diagnostic = .{ .message = "relocate destination is initialized", .marker = "relocate($&c, target)" },
    });
}

test "compositional cleanup follows executed transfers across conditional returns" {
    const allocator = std.testing.allocator;
    var environment = try Environment.init(allocator, std.testing.io);
    defer environment.deinit();
    const code =
        \\Resource := (.value: Int32)
        \\drops :: Int32 = 0
        \\implement Deinit#(Resource) (
        \\    .deinit = (.self: $&Resource) -> () {
        \\        drops = drops * 10 + self&.value
        \\    }
        \\)
        \\route := (.swap: Bool, .a: $&Resource, .b: $&Resource, .c: $&Resource, .d: $&Resource) -> () {
        \\    if swap {
        \\        return
        \\    } else {
        \\        relocate(a, d)
        \\        relocate(b, c)
        \\    }
        \\}
        \\run := (.flag: Bool) -> (.status_code: Int32 = 0) {
        \\    {
        \\        a ::= Resource(1)
        \\        b ::= Resource(2)
        \\        c ::= Resource(3)
        \\        d ::= Resource(4)
        \\        deinit($&c)
        \\        deinit($&d)
        \\        route(flag, $&a, $&b, $&c, $&d)
        \\    }
        \\    if flag { if drops != 3421 { status_code = 3 } } else { if drops != 3412 { status_code = 4 } }
        \\}
    ;
    inline for (.{ "false", "true" }) |skip| {
        try std.testing.expectEqual(@as(i128, 0), try environment.execute(.{
            .name = "owner_skip_" ++ skip,
            .files = &.{.{ .path = "main.rg", .code = code ++ "\nmain := () -> (.status_code: Int32 = 0) { status_code = run(" ++ skip ++ ") }" }},
        }, .{}));
    }
}

test "compositional destruction through a formal vacates the referent and preserves its backing" {
    const allocator = std.testing.allocator;
    var environment = try Environment.init(allocator, std.testing.io);
    defer environment.deinit();
    _ = try environment.check(.{
        .name = "borrowed_destruction",
        .files = &.{.{ .path = "main.rg", .code =
        \\Resource := (.value: Int32)
        \\implement Deinit#(Resource) (.deinit = (.self: $&Resource) -> () {})
        \\retire_resource := (.resource: $&Resource) -> () { deinit(resource) }
        \\relay_resource := (.resource: $&Resource) -> () { retire_resource(resource) }
        \\main := () -> () { x ::= Resource(1) relay_resource($&x) }
        }},
        .check_graph = struct {
            fn check(graph: *const @import("global/graph.zig").GlobalSemanticGraph) !void {
                var publisher = FunctionEffects.Publisher.init(allocator, graph);
                defer publisher.deinit();
                var checked: usize = 0;
                for (graph.functions.items, 0..) |function, index| {
                    if (function.body == null) continue;
                    const name = graph.text(graph.declarationSourceName(function.declaration));
                    if (!std.mem.eql(u8, name, "relay_resource") and !std.mem.eql(u8, name, "retire_resource")) continue;
                    const pub_flow = try publisher.inferFlow(@enumFromInt(index));
                    try std.testing.expectEqual(@as(usize, 1), pub_flow.effects.effects.items.len);
                    const effect = pub_flow.effects.effects.items[0];
                    const mapping = try allocator.alloc(u32, effect.ports.len);
                    defer allocator.free(mapping);
                    @memset(mapping, 0);
                    var properties: usize = 0;
                    for (effect.ports, 0..) |port, i| {
                        const leaf = effect.exitLeaf(i, mapping, null) orelse return error.UnknownExit;
                        switch (port.kind) {
                            .generation => try std.testing.expect(leaf == .fresh),
                            .occupancy => try std.testing.expect(leaf == .boolean and !leaf.boolean),
                            .custody => try std.testing.expect(leaf == .vacant_custody),
                            .backing_valid => try std.testing.expect(effect.exitPreservesEntry(i)),
                            else => continue,
                        }
                        properties += 1;
                    }
                    try std.testing.expectEqual(@as(usize, 4), properties);
                    checked += 1;
                }
                try std.testing.expectEqual(@as(usize, 2), checked);
            }
        }.check,
    });
}

test "compositional destruction consumes the token moved into a reusable slot" {
    const allocator = std.testing.allocator;
    var environment = try Environment.init(allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\Resource := (.value: Int32)
        \\drops :: Int32 = 0
        \\implement Deinit#(Resource) (.deinit = (.self: $&Resource) -> () { drops = drops * 10 + self&.value })
        \\destroy := (.resource: $&Resource) -> () { deinit(resource) }
        \\relay := (.resource: $&Resource) -> () { destroy(resource) }
        \\finish := (.source: $&Resource, .slot: $&Resource) -> () {
        \\    relocate(source, slot)
        \\    relay(slot)
        \\}
        \\main := () -> (.status_code: Int32 = 0) {
        \\    {
        \\        x ::= Resource(1)
        \\        y ::= Resource(2)
        \\        z ::= Resource(3)
        \\        deinit($&y)
        \\        finish($&x, $&y)
    ;
    const suffix =
        \\    }
        \\    if drops != 213 { status_code = 1 }
        \\}
    ;
    try std.testing.expectEqual(@as(i128, 0), try environment.execute(.{
        .name = "destroy_moved",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n        relocate($&z, $&y)\n" ++ suffix }},
    }, .{}));
    _ = try environment.check(.{
        .name = "destroyed_slot_read",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n        if y.value != 1 { abort }\n" ++ suffix }},
        .diagnostic = .{ .message = "cannot read an uninitialized value", .marker = "value != 1" },
    });
}

test "compositional choice retains its destructor when the payload only borrows" {
    const allocator = std.testing.allocator;
    var environment = try Environment.init(allocator, std.testing.io);
    defer environment.deinit();
    try std.testing.expectEqual(@as(i128, 0), try environment.execute(.{
        .name = "choice_envelope_cleanup",
        .files = &.{.{ .path = "main.rg", .code =
        \\drops :: Int32 = 0
        \\Handle: Type = (..left(.reference: &Int32), ..right(.reference: &Int32))
        \\implement Deinit#(Handle) (.deinit = (.self: $&Handle) -> () { drops = drops + 1 })
        \\forward := (.input: Handle) -> (.result: Handle) { result = ~input }
        \\main := () -> (.status_code: Int32 = 0) {
        \\    {
        \\        source: Int32 = 42
        \\        handle: Handle = ..left(.reference = &source)
        \\        moved := forward(~handle)
        \\    }
        \\    if drops != 1 { status_code = 1 }
        \\}
        }},
    }, .{}));
}

test "compositional reference copies retain the target before local or field reassignment" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\Record := (.ref: &Int32)
        \\main := () -> (.status_code: Int32 = 0) {
        \\    a :: Int32 = 42
        \\    b :: Int32 = 7
        \\    vacant :: Int32
    ;
    inline for (.{
        .{ "field", "record :: Record = (.ref = &a)", "record.ref" },
        .{ "local", "current :: &Int32 = &a", "current" },
    }) |case| {
        const expression = case[2];
        const retarget = prefix ++ "\n    " ++ case[1] ++ "\n    saved ::= " ++ expression ++ "\n    " ++ expression ++ " = &b\n";
        const read = "\n    status_code = saved&\n}";
        try std.testing.expectEqual(@as(i128, 42), try environment.execute(.{
            .name = "saved_before_retarget_" ++ case[0],
            .files = &.{.{ .path = "main.rg", .code = retarget ++ "    relocate($&b, $&vacant)" ++ read }},
        }, .{}));
        _ = try environment.check(.{
            .name = "expired_before_retarget_" ++ case[0],
            .files = &.{.{ .path = "main.rg", .code = retarget ++ "    relocate($&a, $&vacant)" ++ read }},
            .diagnostic = .{ .message = "reference observes an expired storage generation" },
        });
        _ = try environment.check(.{
            .name = "expired_after_retarget_" ++ case[0],
            .files = &.{.{ .path = "main.rg", .code = retarget ++ "    relocate($&b, $&vacant)\n    status_code = " ++ expression ++ "&\n}" }},
            .diagnostic = .{ .message = "reference observes an expired storage generation" },
        });
    }
}

test "compositional member loads validate traversal without rebinding the captured reference" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\Item := (.ptr: &Int32, .tag: Int32)
        \\implement Deinit#(Item) (.deinit = (.self: $&Item) -> () {})
        \\Holder := (.view: &Item)
        \\choose := (.a: &Item, .b: &Item, .first: Bool) -> (.p: &Item) {
        \\    if first { p = a } else { p = b }
        \\}
        \\extract := (.a: &Item, .b: &Item, .first: Bool) -> (.p: &Int32) {
        \\    selected ::= choose(.a = a, .b = b, .first = first).p
        \\    p = selected&.ptr
        \\}
        \\read := (.p: &Item) -> (.n: Int32) { n = p&.ptr& }
        \\main := () -> (.status_code: Int32 = 0) {
        \\    x :: Int32 = 7
        \\    y :: Int32 = 42
        \\    vacant :: Int32
        \\    a :: Item = (.ptr = &x, .tag = 1)
        \\    b :: Item = (.ptr = &y, .tag = 2)
        \\    record :: Holder = (.view = &a)
        \\    record.view = &b
    ;
    const load =
        \\
        \\    saved ::= record.view&.ptr
        \\    returned ::= extract(.a = &a, .b = record.view, .first = false).p
        \\    b.ptr = &x
    ;
    const drop = "\n    deinit(.self = $&b)";
    const use = "\n    if returned& != saved& { abort }\n    status_code = saved&\n}";
    // The slot no longer contains either copy. Its destruction cannot
    // retire y. Both snapshots must remain tied to y, even after a call.
    try std.testing.expectEqual(@as(i128, 42), try environment.execute(.{
        .name = "detached_snapshots",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ load ++ drop ++ "\n    relocate($&x, $&vacant)" ++ use }},
    }, .{}));
    const expired = "reference observes an expired storage generation";
    _ = try environment.check(.{
        .name = "detached_snapshot_expired",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ load ++ drop ++ "\n    relocate($&y, $&vacant)" ++ use }},
        .diagnostic = .{ .message = expired, .marker = "returned& !=" },
    });
    inline for (.{ "read(.p = record.view).n", "record.view&.ptr&" }, 0..) |read, n| {
        inline for (.{ drop, "\n    relocate($&y, $&vacant)" }, 0..) |invalidate, k| {
            _ = try environment.check(.{
                .name = std.fmt.comptimePrint("member_load_{d}_{d}", .{ n, k }),
                .files = &.{.{ .path = "main.rg", .code = prefix ++ invalidate ++ "\n    status_code = " ++ read ++ "\n    abort\n}" }},
                .diagnostic = .{ .message = expired },
            });
        }
    }
}

test "compositional Virtual checks address operands independently of method selection" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\Sink#(.T: Type): Contract = (
        \\    .put: (.self: &T, .data: RawPointer#(UInt8)) -> () where { no_access() }
        \\)
        \\Cell := (.value: Int32)
        \\Other := (.tag: Bool, .value: Int32)
        \\implement Sink#(Cell) (.put = (.self: &Cell, .data: RawPointer#(UInt8)) -> () {})
        \\implement Sink#(Other) (.put = (.self: &Other, .data: RawPointer#(UInt8)) -> () {})
        \\Holder := (.sink: Virtual#(Sink))
        \\main := () -> (.status_code: Int32 = 0) {
        \\    ffi ::= ForeignFunctionInterface()
        \\    release ::= Virtual#(Deallocator)($&ffi)
        \\    anchor ::= erase_reference#(ForeignFunctionInterface)(.base = $&ffi).reference
        \\    cell ::= Cell(1)
        \\    first ::= Virtual#(Sink)(&cell)
    ;
    const another =
        \\
        \\    other ::= Other(false, 2)
        \\    second ::= Virtual#(Sink)(&other)
    ;
    const storage =
        \\
        \\    holder ::= Holder(first)
        \\    key :: UInt8 = 7
        \\    vacant :: UInt8
        \\    bound ::= erase_reference#(UInt8)(.base = &key).reference
        \\    attempt ::= acquire_heap_storage(.size = 32, .alignment = 8, .ffi = $&ffi)
        \\    match attempt {
        \\        ..error _ { abort }
        \\        ..ok ~item {
        \\            range ::= establish_allocation(.storage = ~item, .size = 16, .alignment = 8, .deallocator = release, .anchor = anchor).allocation
        \\            data ::= range.data
    ;
    const expire = "\n            relocate($&key, $&vacant)";
    const end = "\n        }\n    }\n}";
    const stop = "\n            abort" ++ end;
    inline for (.{ "", another }, .{ "first", "holder.sink" }, .{ "known", "erased" }) |provider, receiver, mode| {
        const ready = prefix ++ provider ++ storage;
        const call = "\n            Sink#().put(&" ++ receiver ++ ", depend_on#(RawPointer#(UInt8))(.value = data, .on = bound).result)";
        try std.testing.expectEqual(@as(i128, 0), try environment.execute(.{
            .name = mode ++ "_address",
            .files = &.{.{ .path = "main.rg", .code = ready ++ call ++ expire ++ end }},
        }, .{}));
        _ = try environment.check(.{
            .name = mode ++ "_anchor_expired",
            .files = &.{.{ .path = "main.rg", .code = ready ++ expire ++ call ++ stop }},
            .diagnostic = .{ .message = "reference observes an expired storage generation", .marker = "depend_on#" },
        });
        _ = try environment.check(.{
            .name = mode ++ "_backing_retired",
            .files = &.{.{ .path = "main.rg", .code = ready ++ "\n            deinit(.self = $&range)" ++ call ++ stop }},
            .diagnostic = .{ .message = "reference requires live backing storage", .marker = "data, .on" },
        });
    }
}

test "compositional Virtual reads current fields through a captured receiver" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\Item := (.ptr: &Int32)
        \\implement Deinit#(Item) (.deinit = (.self: $&Item) -> () {})
        \\ReadRole := (.source: &Int32)
        \\read_effect := (.self: &ReadRole) -> (.d: Int32) { d = self&.source& }
        \\View#(.T: Type): Contract = (
        \\    .get: (.self: &T) -> (.d: Int32) where effects_like(read_effect)
        \\)
        \\implement View#(Item) (
        \\    .get = (.self: &Item) -> (.d: Int32) { d = self&.ptr& }
        \\)
        \\pass := (.source: Virtual#(View)) -> (.result: Virtual#(View)) { result = source }
        \\main := () -> (.status_code: Int32 = 0) {
        \\    x :: Int32 = 7
        \\    y :: Int32 = 11
        \\    z :: Int32 = 42
        \\    vacant :: Int32
        \\    a :: Item = (.ptr = &x)
        \\    b :: Item = (.ptr = &y)
        \\    current :: &Item = &a
        \\    current = &b
        \\    initial ::= Virtual#(View)(current)
        \\    active ::= pass(.source = initial).result
        \\    current = &a
        \\    b.ptr = &z
    ;
    const call = "\n    status_code = View#().get(&active).d\n}";
    // Neither the variable used at construction nor the old contents of
    // the receiver determine which target is read by the method.
    inline for (.{ "x", "y" }) |expired| {
        try std.testing.expectEqual(@as(i128, 42), try environment.execute(.{
            .name = "reached_receiver_after_" ++ expired,
            .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n    relocate($&" ++ expired ++ ", $&vacant)" ++ call }},
        }, .{}));
    }
    inline for (.{ "deinit(.self = $&b)", "relocate($&z, $&vacant)" }, 0..) |invalidate, k| {
        _ = try environment.check(.{
            .name = std.fmt.comptimePrint("expired_receiver_path_{d}", .{k}),
            .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n    " ++ invalidate ++ call }},
            .diagnostic = .{ .message = "reference observes an expired storage generation" },
        });
    }
}

test "compositional custody is relative to the selected value at the time of access" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\Item := (.digit: Int32)
        \\implement Deinit#(Item) (.deinit = (.self: $&Item) -> () {})
        \\Pair := (.left: Item, .right: Item)
        \\Record := (.ref: &Pair)
        \\read := (.p: &Pair) -> (.n: Int32) { n = p&.left.digit }
        \\choose := (.a: &Pair, .b: &Pair, .branch: Bool) -> (.p: &Pair) {
        \\    if branch { p = a } else { p = b }
        \\}
        \\main := () -> (.status_code: Int32 = 0) {
        \\    a :: Pair = (.left = (.digit = 42), .right = (.digit = 10))
        \\    b :: Pair = (.left = (.digit = 7), .right = (.digit = 14))
        \\    record :: Record = (.ref = &a)
        \\    saved ::= record.ref
        \\    record.ref = &b
        \\    selected ::= choose(.a = saved, .b = record.ref, .branch = false).p
    ;
    const drop = "\n    deinit(.self = $&b.left)";
    try std.testing.expectEqual(@as(i128, 42), try environment.execute(.{
        .name = "selected_sibling",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ drop ++ "\n    if selected&.right.digit != 14 { abort }\n    status_code = read(.p = saved).n\n}" }},
    }, .{}));
    const observe = "\n    field ::= &selected&.left";
    const use = "\n    status_code = field&.digit\n}";
    _ = try environment.check(.{
        .name = "selected_old_member",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ observe ++ drop ++ use }},
        .diagnostic = .{ .message = "reference observes an expired storage generation", .marker = "digit\n}" },
    });
    _ = try environment.check(.{
        .name = "selected_empty_member",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ drop ++ observe ++ use }},
        .diagnostic = .{ .message = "cannot read an uninitialized value", .marker = "digit\n}" },
    });
    const view =
        \\View#(.T: Type): Contract = (.get: (.self: &T) -> (.n: Int32) where {})
        \\implement View#(Pair) (.get = (.self: &Pair) -> (.n: Int32) { n = self&.left.digit })
        \\Holder := (.handle: Virtual#(View))
        \\
    ;
    const held = view ++ prefix ++ "\n    handle ::= Virtual#(View)(selected)\n    holder ::= Holder(handle)";
    const invoke = "\n    status_code = View#().get(&holder.handle).n\n}";
    try std.testing.expectEqual(@as(i128, 7), try environment.execute(.{
        .name = "live_receiver_field",
        .files = &.{.{ .path = "main.rg", .code = held ++ "\n    deinit(.self = $&b.right)" ++ invoke }},
    }, .{}));
    _ = try environment.check(.{
        .name = "vacant_receiver_field",
        .files = &.{.{ .path = "main.rg", .code = held ++ drop ++ invoke }},
        .diagnostic = .{ .message = "cannot read an uninitialized value" },
    });
    // A check only on the container would accept all four reads.
    inline for (.{ "record.ref&.left.digit", "selected&.left.digit", "read(.p = record.ref).n", "read(.p = selected).n" }, 0..) |read, n| {
        _ = try environment.check(.{
            .name = std.fmt.comptimePrint("selected_empty_child_{d}", .{n}),
            .files = &.{.{ .path = "main.rg", .code = prefix ++ drop ++ "\n    status_code = " ++ read ++ "\n    abort\n}" }},
            .diagnostic = .{ .message = "cannot read an uninitialized value" },
        });
    }
}

test "compositional relocation transports the stored observation without recapturing it" {
    const allocator = std.testing.allocator;
    var environment = try Environment.init(allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\Item := (.value: Int32)
        \\implement Deinit#(Item) (.deinit = (.self: $&Item) -> () {})
        \\Holder := (.view: &Item)
        \\implement Deinit#(Holder) (.deinit = (.self: $&Holder) -> () {})
        \\forward := (.a: $&Holder, .b: $&Holder) -> () { relocate(a, b) }
        \\main := () -> (.status_code: Int32 = 0) {
        \\    x ::= Item(42)
        \\    y ::= Item(13)
        \\    a ::= Holder(&x)
        \\    b ::= Holder(&y)
        \\    deinit($&b)
    ;
    inline for (.{ "relocate", "forward" }) |move| {
        const transfer = "\n    " ++ move ++ "($&a, $&b)";
        const read = "\n    status_code = b.view&.value\n}";
        try std.testing.expectEqual(@as(i128, 42), try environment.execute(.{
            .name = "owner_view_" ++ move,
            .files = &.{.{ .path = "main.rg", .code = prefix ++ transfer ++ "\n    deinit($&y)" ++ read }},
        }, .{}));
        const expire = "\n    deinit($&x)";
        inline for (.{ expire ++ transfer, transfer ++ expire }, 0..) |operations, index| {
            _ = try environment.check(.{
                .name = std.fmt.comptimePrint("owner_view_stale_{s}_{d}", .{ move, index }),
                .files = &.{.{ .path = "main.rg", .code = prefix ++ operations ++ read }},
                .diagnostic = .{ .message = "reference observes an expired storage generation", .marker = "value\n}" },
            });
        }
    }
}

test "compositional initialization keeps a single owner and rejects contradictory slot promises" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\Item := (.counter: $&Int32)
        \\implement Deinit#(Item) (
        \\    .deinit = (.self: $&Item) -> () { self&.counter& = self&.counter& + 1 }
        \\)
        \\put := (.destination: $&Item, .value: Item) -> () {
        \\    trusted_opaque_move#(Item)(destination, ~value)
        \\}
        \\main := () -> () {
        \\    p :: Int32 = 0
        \\    source :: Item = (.counter = $&p)
        \\    slot :: Item
        \\    put($&slot, ~source)
        \\
    ;
    inline for (.{
        .{ "again", "    twice ::= ~source", "~source\n}", "cannot move a value from an empty slot" },
        .{ "occupied", "    second :: Item = (.counter = $&p)\n    put($&slot, ~second)", "trusted_opaque_move#(Item)", "cleanup could not account for the storage's destruction obligation" },
        .{ "stale", "    saved ::= &slot\n    moved ::= ~slot\n    read ::= saved&.counter", "counter\n}", "reference observes an expired storage generation" },
    }) |route| {
        _ = try environment.check(.{
            .name = "tracked_slot_" ++ route[0],
            .files = &.{.{ .path = "main.rg", .code = prefix ++ route[1] ++ "\n}" }},
            .diagnostic = .{ .message = route[3], .marker = route[2], .exact = true },
        });
    }
}

test "compositional exact opaque moves and writes share destination validation and source consumption" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\main := () -> (.status_code: Int32) {
        \\    source :: Int32 = 42
        \\    slot :: Int32 = 7
        \\    saved ::= $&slot
    ;
    inline for (.{
        .{ "ordinary", "saved&= ~source" },
        .{ "opaque", "trusted_opaque_move#(Int32)(.destination = saved, .source = ~source)" },
    }) |route| {
        const store = "\n    " ++ route[1] ++ "\n";
        const read = "    status_code = slot\n}";
        try std.testing.expectEqual(@as(i128, 42), try environment.execute(.{
            .name = route[0] ++ "_saved_destination",
            .files = &.{.{ .path = "main.rg", .code = prefix ++ store ++ read }},
        }, .{}));
        _ = try environment.check(.{
            .name = route[0] ++ "_consumed_source",
            .files = &.{.{ .path = "main.rg", .code = prefix ++ store ++ "    status_code = source\n}" }},
            .diagnostic = .{ .message = "cannot read an uninitialized value", .marker = "source\n}" },
        });
        _ = try environment.check(.{
            .name = route[0] ++ "_expired_destination",
            .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n    vacant :: Int32\n    relocate($&slot, $&vacant)" ++ store ++ read }},
            .diagnostic = .{ .message = "reference observes an expired storage generation", .marker = route[1] },
        });
    }
}

test "compositional isolated input carries native data without ambient grants" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\Payload: CStruct = (.number: CInt)
        \\Callback(.data: Payload) -> (.result: CInt): CFunctionPointer(.isolated = true)
        \\number :: CInt = 42
        \\helper := (.value: CInt) -> (.result: CInt) { result = value }
        \\read_global := () -> (.result: CInt) { result = number }
        \\worker := (.data: Payload) -> (.result: CInt): CFunction {
    ;
    const main =
        \\}
        \\main := () -> () { callback ::= Callback(.function = worker) }
    ;
    _ = try environment.check(.{
        .name = "isolated_payload",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\nresult = helper(data.number)\n" ++ main }},
    });
    _ = try environment.check(.{
        .name = "isolated_payload_global",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\nresult = read_global()\n" ++ main }},
        .diagnostic = .{ .message = "isolated callback cannot read mutable global storage 'number'" },
    });
}

test "compositional isolated entry checks every input decision before erasure" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\Callback(.flag: Bool) -> (.result: CInt): CFunctionPointer(.isolated = true)
        \\number :: CInt = 42
        \\worker := (.flag: Bool) -> (.result: CInt): CFunction {
        \\    if flag { result = 1 } else {
    ;
    const main =
        \\    }
        \\}
        \\main := () -> () { callback ::= Callback(.function = worker) }
    ;
    _ = try environment.check(.{
        .name = "isolated_decision",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\nresult = 2\n" ++ main }},
    });
    _ = try environment.check(.{
        .name = "isolated_decision_global",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\nresult = number\n" ++ main }},
        .diagnostic = .{ .message = "isolated callback cannot read mutable global storage 'number'" },
    });
}

test "compositional isolated entry checks unused pointer fields before reducing inputs" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    _ = try environment.check(.{
        .name = "isolated_unused_pointer",
        .files = &.{.{ .path = "main.rg", .code =
        \\Payload: CStruct = (.address: RawPointer#(Int32))
        \\Callback(.data: Payload) -> (): CFunctionPointer(.isolated = true)
        \\worker := (.data: Payload) -> (): CFunction {}
        \\main := () -> () { callback ::= Callback(.function = worker) }
        }},
        .diagnostic = .{ .message = "compositional safety does not yet support this foreign signature or access contract" },
    });
}

test "compositional worker input requires a handoff even when the buffer is unused" {
    const a = std.testing.allocator;
    var environment = try Environment.init(a, std.testing.io);
    defer environment.deinit();
    const file = for (environment.core.items) |*candidate| {
        if (std.mem.endsWith(u8, candidate.path, "/memory/execution_access.rg")) break candidate;
    } else return error.MissingExecutionAccess;
    const original = file.code;
    const source = try std.mem.concat(a, u8, &.{
        original,
        \\
        \\WorkerPayload := (.value: $&Int32)
        \\WorkerAddress(.invocation: _ExecutionInvocation) -> (): CFunctionPointer(.isolated = true)
        \\probe_worker := (.invocation: _ExecutionInvocation) -> (): CFunction {
        \\    anchor: UInt8 = 0
        \\    root ::= erase_reference#(UInt8)(.base = &anchor)
        \\    slot ::= _execution_input#(WorkerPayload)(.invocation = invocation, .anchor = root)
        \\}
        \\probe_entry := () -> () { entry ::= WorkerAddress(.function = probe_worker) }
        \\
        ,
    });
    defer a.free(source);
    file.code = source;
    defer file.code = original;
    _ = try environment.check(.{
        .name = "unbound_worker_input",
        .files = &.{.{ .path = "main.rg", .code = "main := () -> () { probe_entry() }" }},
        .diagnostic = .{ .origin = .bundled_core, .message = "worker input without a verified execution handoff" },
    });
}

test "compositional worker payload copies retain the selected referent through ordinary calls" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\Payload := (.first: &Int32, .second: &Int32)
        \\read := (.input: Payload) -> (.result: Int32) { result = input.second& }
        \\worker := (.slot: &Payload) -> (.result: Int32) {
        \\    snapshot ::= slot&
        \\    result = read(snapshot)
        \\}
        \\main := () -> (.status_code: Int32) {
        \\    missing :: Int32
        \\    live: Int32 = 42
    ;
    try std.testing.expectEqual(@as(i128, 42), try environment.execute(.{
        .name = "live_captured_field",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n" ++
            \\    payload: Payload = (.first = &missing, .second = &live)
            \\    status_code = worker(&payload)
            \\}
        }},
    }, .{}));
    _ = try environment.check(.{
        .name = "vacant_captured_field",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n" ++
            \\    payload: Payload = (.first = &live, .second = &missing)
            \\    status_code = worker(&payload)
            \\}
        }},
        .diagnostic = .{ .message = "cannot read an uninitialized value" },
    });
}

test "compositional sequence evaluates the call result once and keeps its obligations" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const main =
        \\main := () -> (.status_code: Int32) {
        \\    args: inputs_of#(compute) = ()
        \\    value ::= invoke#(compute)(.args = ~args)
        \\    status_code = value
        \\}
    ;
    try std.testing.expectEqual(@as(i128, 42), try environment.execute(.{
        .name = "sequence_return",
        .files = &.{.{ .path = "main.rg", .code =
        \\count :: Int32 = 41
        \\compute := () -> (.result: Int32) { count = count + 1 result = count }
        ++ "\n" ++ main }},
    }, .{}));
    _ = try environment.check(.{
        .name = "sequence_failure",
        .files = &.{.{ .path = "main.rg", .code =
        \\compute := () -> (.result: Int32) { vacant :: Int32 alias := &vacant result = alias& }
        ++ "\n" ++ main }},
        .diagnostic = .{ .message = "cannot read an uninitialized value" },
    });
}

test "compositional sequence initializes Void only after a normal call" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    try std.testing.expectEqual(@as(i128, 42), try environment.execute(.{
        .name = "sequence_void_result",
        .files = &.{.{ .path = "main.rg", .code =
        \\count :: Int32 = 41
        \\increment := () -> () { count = count + 1 }
        \\main := () -> (.status_code: Int32) {
        \\    args: inputs_of#(increment) = ()
        \\    value ::= invoke#(increment)(.args = ~args)
        \\    status_code = count
        \\}
        }},
    }, .{}));
}

test "compositional private record moves consume slots and preserve their referents" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\Pair := (.first: &Int32, .second: &Int32)
        \\read := (.source: &Int32) -> (.result: Int32) { result = source& }
        \\main := () -> (.status_code: Int32) {
        \\    number: Int32 = 21
        \\    pair: Pair = (.first = &number, .second = &number)
    ;
    const take = "\n    left ::= read(~pair.first)\n";
    try std.testing.expectEqual(@as(i128, 42), try environment.execute(.{
        .name = "private_sibling",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ take ++
            \\    right ::= read(~pair.second)
            \\    status_code = left + right
            \\}
        }},
    }, .{}));
    try std.testing.expectEqual(@as(i128, 42), try environment.execute(.{
        .name = "private_field_snapshot",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n" ++
            \\    snapshot ::= ~pair.first
            \\    status_code = snapshot& + pair.second&
            \\}
        }},
    }, .{}));
    _ = try environment.check(.{
        .name = "private_conditional_move",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n" ++
            \\    if number == 21 { consumed ::= read(~pair.first) }
            \\    status_code = pair.first&
            \\}
        }},
        .diagnostic = .{ .message = "cannot read an uninitialized value" },
    });
    inline for (.{
        "status_code = read(~pair.first)",
        "other ::= ~pair status_code = other.second&",
    }) |body| {
        _ = try environment.check(.{
            .name = "private_double_move",
            .files = &.{.{ .path = "main.rg", .code = prefix ++ take ++ "    " ++ body ++ "\n}" }},
            .diagnostic = .{ .message = "cannot move a value from an empty slot" },
        });
    }
    inline for (.{ "pair.first&", "read(pair.first)" }) |use| {
        _ = try environment.check(.{
            .name = "private_read_after_move",
            .files = &.{.{ .path = "main.rg", .code = prefix ++ take ++ "    status_code = " ++ use ++ "\n}" }},
            .diagnostic = .{ .message = "cannot read an uninitialized value" },
        });
    }
}

test "compositional private input moves consume the selected subtree independently of layout order" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\View := (.pointer: &Int32, .scalar: Int32)
        \\read := (.source: &Int32) -> (.value: Int32) { value = source& }
        \\check := (.input: View) -> (.result: Int32) {
    ;
    const suffix =
        \\}
        \\main := () -> () {
        \\    n :: Int32 = 21
        \\    pair ::= View(&n, 21)
        \\    if check(pair).result != 42 { abort }
        \\}
    ;
    const field = "\n    left ::= read(~input.pointer)\n";
    const whole = "\n    other ::= ~input\n    left ::= read(other.pointer)\n";
    const scalar = "    result = left + input.scalar\n";
    _ = try environment.check(.{
        .name = "moved_input_sibling",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ field ++ scalar ++ suffix }},
    });
    inline for (.{ field ++ "    result = left + input.pointer&\n", whole ++ scalar }) |body| {
        _ = try environment.check(.{
            .name = "moved_input_read",
            .files = &.{.{ .path = "main.rg", .code = prefix ++ body ++ suffix }},
            .diagnostic = .{ .message = "cannot read an uninitialized value" },
        });
    }
}

test "compositional private packed invocation transfers the snapshot once" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\write := (.value: $&Int32) -> () { value& = 42 }
        \\main := () -> (.status_code: Int32) {
        \\    number :: Int32 = 1
        \\    args: inputs_of#(write) = (.value = $&number)
        \\    invoked ::= invoke#(write)(.args = ~args)
    ;
    try std.testing.expectEqual(@as(i128, 42), try environment.execute(.{
        .name = "private_packed",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n    status_code = number\n}" }},
    }, .{}));
    _ = try environment.check(.{
        .name = "private_packed_reused",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n    invoke#(write)(.args = ~args)\n    status_code = number\n}" }},
        .diagnostic = .{ .message = "cannot move a value from an empty slot" },
    });
}

test "compositional private moves through results keep mixed record fields together" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\Payload := (.number: Int32, .alias: &Int32)
        \\forward := (.input: Payload) -> (.result: Payload) { result = input }
        \\main := () -> (.status_code: Int32) {
        \\    number: Int32 = 20
        \\    input: Payload = (.number = 22, .alias = &number)
        \\    value ::= forward(input)
        \\    moved ::= ~value
    ;
    try std.testing.expectEqual(@as(i128, 42), try environment.execute(.{
        .name = "private_mixed_result",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n    status_code = moved.number + moved.alias&\n}" }},
    }, .{}));
    inline for (.{ "value.number", "value.alias&" }) |use| {
        _ = try environment.check(.{
            .name = "private_mixed_result_reused",
            .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n    status_code = " ++ use ++ "\n}" }},
            .diagnostic = .{ .message = "cannot read an uninitialized value" },
        });
    }
}

test "compositional worker publication initializes only the invocation output" {
    const a = std.testing.allocator;
    var environment = try Environment.init(a, std.testing.io);
    defer environment.deinit();
    const file = for (environment.core.items) |*candidate| {
        if (std.mem.endsWith(u8, candidate.path, "/memory/execution_access.rg")) break candidate;
    } else return error.MissingExecutionAccess;
    const original = file.code;
    inline for (.{ "", "    if slot& == 0 { return }", "    if slot& == 0 { abort }" }, 0..) |branch, scenario| {
        const source = try std.mem.concat(a, u8, &.{
            original,
            \\
            \\PublishAddress(.invocation: _ExecutionInvocation) -> (): CFunctionPointer(.isolated = true)
            \\publish_entry := () -> () { entry ::= PublishAddress(.function = publish_worker) }
            \\publish_worker := (.invocation: _ExecutionInvocation) -> (): CFunction {
            \\    anchor: UInt8 = 0
            \\    root ::= erase_reference#(UInt8)(.base = &anchor)
            \\    slot ::= _execution_input#(Int32)(.invocation = invocation, .anchor = root)
            ,
            "\n" ++ branch ++ "\n",
            \\    value: Int32 = 42
            \\    _initialize_task_output#(Int32)(.invocation = invocation, .value = ~value)
            \\}
            \\
            ,
        });
        defer a.free(source);
        file.code = source;
        defer file.code = original;
        _ = try environment.check(.{
            .name = "worker_output",
            .files = &.{.{ .path = "main.rg", .code = "main := () -> () { publish_entry() }" }},
            .diagnostic = .{ .origin = .bundled_core, .message = "worker input without a verified execution handoff" },
            .check_graph = struct {
                fn check(graph: *const @import("global/graph.zig").GlobalSemanticGraph) !void {
                    var publisher = FunctionEffects.Publisher.init(std.testing.allocator, graph);
                    defer publisher.deinit();
                    for (graph.functions.items, 0..) |function, index| {
                        if (function.body == null or !std.mem.eql(u8, graph.text(graph.declarationSourceName(function.declaration)), "publish_worker")) continue;
                        const flow = try publisher.inferFlow(@enumFromInt(index));
                        try std.testing.expect(flow.worker != null and flow.worker.?.output != null);
                        const invocation = graph.binding_refs.items[function.input_bindings.start];
                        var missing = false;
                        for (flow.effects.effects.items) |*alternative| {
                            for (alternative.checks.items) |obligation| {
                                const origin = obligation.origin orelse continue;
                                if (flow.diagnostic_sites[@intFromEnum(origin)].step == FunctionEffects.DiagnosticSite.output_required_step)
                                    missing = true;
                            }
                        }
                        try std.testing.expectEqual(scenario == 1, missing);
                        if (scenario != 0) return;
                        const effect = &flow.effects.effects.items[0];
                        const Effect = @import("safety/effect_summary.zig").EffectSummary;
                        const alloc = std.testing.allocator;
                        const mapping = try alloc.alloc(u32, flow.inputs.len);
                        defer alloc.free(mapping);
                        const entry = try alloc.alloc(Effect.Value, flow.inputs.len);
                        defer alloc.free(entry);
                        const exit = try alloc.alloc(Effect.Value, flow.inputs.len);
                        defer alloc.free(exit);
                        var destination: ?usize = null;
                        for (flow.inputs, 0..) |port, i| {
                            const output = port.binding == invocation;
                            mapping[i] = port.property.region;
                            entry[i] = switch (port.property.kind) {
                                .execution_receipt => .{ .acquisition_receipt = .{ .invocation = 0, .name = 1 } },
                                .generation, .generation_snapshot => .{ .generation = .{ .invocation = 0, .name = mapping[i] } },
                                .custody => .{ .custody = null },
                                .occupancy => blk: {
                                    if (output) destination = i;
                                    break :blk .{ .boolean = !output };
                                },
                                .authority, .read_authority, .backing_valid => .{ .boolean = true },
                                else => return error.UnexpectedWorkerPort,
                            };
                        }
                        try std.testing.expectEqual(Effect.Outcome.normal, try effect.executeChecked(alloc, mapping, entry, exit, 1));
                        entry[destination orelse return error.MissingOutput].boolean = true;
                        try std.testing.expectEqualDeep(entry, exit);
                        try std.testing.expect(try effect.executeChecked(alloc, mapping, entry, exit, 2) == .failure);
                        entry[destination.?].boolean = false;
                        var denied: usize = 0;
                        for (flow.inputs, 0..) |port, i| {
                            if (port.binding != invocation and port.property.kind != .execution_receipt) continue;
                            const saved = entry[i];
                            defer entry[i] = saved;
                            entry[i] = switch (port.property.kind) {
                                .execution_receipt => .absent_receipt,
                                .generation_snapshot => .{ .generation = .{ .invocation = 0, .name = 99 } },
                                .authority, .backing_valid => .{ .boolean = false },
                                else => continue,
                            };
                            try std.testing.expect(try effect.executeChecked(alloc, mapping, entry, exit, 2) == .failure);
                            denied += 1;
                        }
                        try std.testing.expectEqual(4, denied);
                        return;
                    }
                    return error.MissingWorker;
                }
            }.check,
        });
    }
}

test "compositional worker handoff checks types before erasure without granting access" {
    const a = std.testing.allocator;
    var environment = try Environment.init(a, std.testing.io);
    defer environment.deinit();
    const file = for (environment.core.items) |*candidate| {
        if (std.mem.endsWith(u8, candidate.path, "/memory/execution_access.rg")) break candidate;
    } else return error.MissingExecutionAccess;
    const original = file.code;
    inline for (.{ "Int32", "UInt32", "Int32" }, .{ "Int32", "Int32", "UInt32" }, 0..) |input, output, index| {
        const source = try std.mem.concat(a, u8, &.{
            original,
            \\
            \\handoff_worker := (.invocation: _ExecutionInvocation) -> (): CFunction {
            \\    anchor: UInt8 = 0
            \\    root ::= erase_reference#(UInt8)(.base = &anchor)
            \\    slot ::= _execution_input#(Int32)(.invocation = invocation, .anchor = root)
            \\    value: Int32 = 42
            \\    _initialize_task_output#(Int32)(.invocation = invocation, .value = ~value)
            \\}
            \\Carrier := (.first: _ExecutionOffer, .second: _ExecutionOffer)
            \\pack_access := (.a: _ExecutionOffer, .b: _ExecutionOffer) -> (.result: Carrier) { result = (.first = ~b, .second = ~a) }
            \\relay_access := (.a: _ExecutionOffer, .b: _ExecutionOffer) -> (.result: Carrier) { result = pack_access(~a, ~b) }
            \\handoff_entry := () -> () {
            \\    entry := _TaskEntry(.function = handoff_worker)
            ,
            "\n    payload :: " ++ input ++ " = 0\n    other :: " ++ input ++ " = 0\n",
            "    receipt ::= _execution_lend#(" ++ input ++ ", " ++ output ++ ")(.inputs = $&payload, .entry = entry)\n",
            "    second ::= _execution_lend#(" ++ input ++ ", " ++ output ++ ")(.inputs = $&other, .entry = entry)\n    carrier ::= relay_access(~receipt, ~second)\n}\n",
        });
        defer a.free(source);
        file.code = source;
        defer file.code = original;
        _ = try environment.check(.{
            .name = "worker_signature",
            .files = &.{.{ .path = "main.rg", .code = "main := () -> () { handoff_entry() }" }},
            .diagnostic = .{ .origin = .bundled_core, .message = if (index == 0) "worker input without a verified execution handoff" else "worker buffer types do not match the execution handoff" },
            .check_graph = if (index != 0) null else struct {
                fn check(graph: *const @import("global/graph.zig").GlobalSemanticGraph) !void {
                    var publisher = FunctionEffects.Publisher.init(std.testing.allocator, graph);
                    defer publisher.deinit();
                    for (graph.functions.items, 0..) |function, id| {
                        if (function.body == null or !std.mem.eql(u8, graph.text(graph.declarationSourceName(function.declaration)), "relay_access")) continue;
                        const flow = try publisher.inferFlow(@enumFromInt(id));
                        var returned = false;
                        for (flow.effects.effects.items) |*effect| {
                            if (!effect.has_normal_exit) continue;
                            returned = true;
                            var transferred: usize = 0;
                            for (flow.outputs, flow.inputs.len..) |port, i| {
                                if (port.property.kind != .execution_receipt) continue;
                                const source_port = effect.exitEntryCoordinate(i) orelse return error.MissingInputReceipt;
                                const source_leaf = flow.inputs[source_port];
                                try std.testing.expect(effect.exitHasNoReceipt(source_port));
                                const name = graph.text(graph.binding(source_leaf.binding).name);
                                try std.testing.expectEqualStrings(if (port.projections[0].field == 0) "b" else "a", name);
                                transferred += 1;
                            }
                            try std.testing.expectEqual(2, transferred);
                            // Rebinding both arguments to one receipt must fail
                            // even when their enclosing owners stay distinct.
                            const mapping = try std.testing.allocator.alloc(u32, effect.ports.len);
                            defer std.testing.allocator.free(mapping);
                            var first: ?u32 = null;
                            for (mapping, 0..) |*slot, n| {
                                slot.* = @intCast(n);
                                if (n >= flow.inputs.len or flow.inputs[n].property.kind != .execution_receipt) continue;
                                if (first) |shared| slot.* = shared else first = slot.*;
                            }
                            try std.testing.expectError(error.ConflictingReceiptBindings, effect.composeCall(std.testing.allocator, effect.ports, mapping, null, null, flow.inputs.len, null));
                        }
                        return std.testing.expect(returned);
                    }
                    return error.MissingRelay;
                }
            }.check,
        });
    }
}

test "compositional loan keeps hidden restrictions across a read and local completion" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\Witness := (.value: Int32)
        \\implement Deinit#(Witness) (.deinit = (.self: $&Witness) -> () {})
        \\run := (.item: $&Int32, .ending: $&Witness) -> () {
        \\    before ::= item&
        \\    receipt ::= execution_begin(.storage = item)
        \\    deinit(.self = ending)
        \\    trusted_execution_complete(.storage = item, .witness = ~receipt)
        \\}
        \\via := (.item: $&Int32, .key: $&Witness, .other: $&Witness) -> () {
        \\    restricted ::= restrict_reference#(.t: $&Int32)(.input = item, .on = key)
        \\    run(restricted, other)
        \\}
        \\main := () -> () {
        \\    cell :: Int32 = 1
        \\    key :: Witness = (.value = 1)
        \\    other :: Witness = (.value = 2)
    ;
    _ = try environment.check(.{
        .name = "end_distinct_witness",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n    via($&cell, $&key, $&other)\n}" }},
    });
    _ = try environment.check(.{
        .name = "end_loan_bound",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n    via($&cell, $&key, $&key)\n}" }},
        .diagnostic = .{ .message = "execution requires a matching live witness and storage authority", .marker = "execution_begin(" },
    });
}

test "compositional execution disposal checks the live leaf on the cleanup edge" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\inspect := (.loan: &ExecutionWitness) -> () {}
        \\forget := (.loan: ExecutionWitness) -> () { copy ::= ~loan }
        \\main := () -> () {
        \\    cell :: Int32 = 1
        \\    ref ::= $&cell
        \\    {
        \\        token ::= execution_begin(.storage = ref)
        \\        inspect(&token)
        \\
    ;
    _ = try environment.check(.{
        .name = "borrow_and_spend",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "trusted_execution_complete(.storage = ref, .witness = ~token) } cell = 2 }" }},
    });
    inline for (.{ "unspent_before_abort", "unspent_in_helper" }, .{ "} abort }", "forget(~token) } }" }) |name, suffix| {
        _ = try environment.check(.{
            .name = name,
            .files = &.{.{ .path = "main.rg", .code = prefix ++ suffix }},
            .diagnostic = .{ .message = "implicitly dropping an execution witness leaves its loan outstanding" },
        });
    }
}

test "compositional worker lend carries an exclusive capture through a wrapper" {
    const a = std.testing.allocator;
    var environment = try Environment.init(a, std.testing.io);
    defer environment.deinit();
    const file = for (environment.core.items) |*candidate| {
        if (std.mem.endsWith(u8, candidate.path, "/memory/execution_access.rg")) break candidate;
    } else return error.MissingExecutionAccess;
    const original = file.code;
    const source = try std.mem.concat(a, u8, &.{
        original,
        \\
        \\LoanPacket := (.first: $&Int32, .second: $&Int32)
        \\loan_worker := (.invocation: _ExecutionInvocation) -> (): CFunction {
        \\    anchor: UInt8 = 0
        \\    root ::= erase_reference#(UInt8)(.base = &anchor)
        \\    slot ::= _execution_input#(LoanPacket)(.invocation = invocation, .anchor = root)
        \\    snapshot ::= slot&
        \\    snapshot.first& = 41
        \\    value: Int32 = snapshot.first&
        \\    _initialize_task_output#(Int32)(.invocation = invocation, .value = ~value)
        \\}
        \\lend_packet := (.packet: $&LoanPacket) -> (.result: _ExecutionOffer) {
        \\    entry := _TaskEntry(.function = loan_worker)
        \\    result = _execution_lend#(LoanPacket, Int32)(.inputs = packet, .entry = entry)
        \\}
        \\forward_request := (.request: TaskRequest) -> (.returned: TaskRequest) {
        \\    returned = ~request
        \\}
        \\refuse_request := (.request: TaskRequest) -> (.returned: TaskRequest) {
        \\    pending ::= ~request
        \\    returned = forward_request(~pending)
        \\}
        \\discard_request := (.request: TaskRequest) -> () {
        \\    rejected ::= ~request
        \\}
        \\Envelope := (.packet: $&LoanPacket, .offer: TaskRequest)
        \\unwrap_offer := (.envelope: Envelope) -> (.returned: TaskRequest) {
        \\    pending ::= ~envelope
        \\    returned = ~pending.offer
        \\}
        \\loan_entry := () -> () {
        \\    number :: Int32 = 1
        \\    other :: Int32 = 2
        \\    packet :: LoanPacket = (.first = $&number, .second = $&other)
        \\    receipt ::= lend_packet($&packet)
        \\}
        \\
        ,
    });
    defer a.free(source);
    const read_other = try std.mem.replaceOwned(u8, a, source, "value: Int32 = snapshot.first&", "value: Int32 = snapshot.second&");
    defer a.free(read_other);
    const abort_after_read = try std.mem.replaceOwned(u8, a, source, "value: Int32 = snapshot.first&", "value: Int32 = snapshot.first&\n    if value == 41 { unused ::= snapshot.second& abort }");
    defer a.free(abort_after_read);
    defer file.code = original;
    // The provider sees only an erased offer. Neither forwarding nor
    // returning it can detach the source from its captured loans.
    const direct = try std.mem.replaceOwned(u8, a, source, "    entry := _TaskEntry(.function = loan_worker)\n", "");
    defer a.free(direct);
    const bound = try std.mem.replaceOwned(u8, a, direct, ".entry = entry", ".entry = _TaskEntry(.function = loan_worker)");
    defer a.free(bound);
    const submission = "receipt ::= lend_packet($&packet)";
    const request = submission ++
        "\n    request ::= forward_request(~receipt)" ++
        "\n    returned ::= refuse_request(~request)";
    const refuse = "\n    discard_request(~returned)";
    const start = "ffi ::= ForeignFunctionInterface()\n    " ++ request ++
        "\n    access ::= _execution_start(.offer = ~returned, .ffi = $&ffi, .inline_run = 1)";
    const joined = "\n    _execution_complete(.receipt = $&access, .ffi = $&ffi, .release = true)";
    const inline_request = "ffi ::= ForeignFunctionInterface()\n    " ++ request ++
        "\n    submitted ::= execute_inline(.request = ~returned, .ffi = $&ffi)";
    const other_packet = "\n    third :: Int32 = 3\n    fourth :: Int32 = 4" ++
        "\n    another :: LoanPacket = (.first = $&third, .second = $&fourth)";
    const cases = [_]struct { name: []const u8, body: []const u8, diagnostic: ?[]const u8 }{
        .{ .name = "worker_joined", .body = start ++ joined ++ "\n    number = 4\n    other = 5", .diagnostic = null },
        .{ .name = "worker_started", .body = start ++ "\n    number = 4" ++ joined, .diagnostic = "authority to write this storage" },
        .{ .name = "worker_copied", .body = "copy :: LoanPacket = packet\n    " ++ start ++ "\n    packet = copy" ++ joined, .diagnostic = null },
        .{ .name = "worker_started_twice", .body = start ++ "\n    second ::= _execution_start(.offer = ~returned, .ffi = $&ffi, .inline_run = 1)\n    abort", .diagnostic = "cannot move a value from an empty slot" },
        .{ .name = "worker_inline", .body = inline_request ++
            "\n    match submitted { ..ok ~task { deinit(.self = $&task) } ..error _ {} }\n    number = 4", .diagnostic = null },
        .{ .name = "worker_inline_pending", .body = inline_request ++
            "\n    match submitted { ..ok ~task { number = 4 abort } ..error _ {} }", .diagnostic = "authority to write this storage" },
        .{ .name = "worker_other_join", .body = start ++ other_packet ++
            "\n    pending ::= lend_packet($&another)" ++
            "\n    second ::= _execution_start(.offer = ~pending, .ffi = $&ffi, .inline_run = 1)" ++
            joined ++ "\n    number = 4\n    third = 5\n    abort", .diagnostic = "authority to write this storage" },
        .{ .name = "worker_submit_refused", .body = "ffi ::= ForeignFunctionInterface()\n    " ++ request ++
            "\n    _execution_refuse(.offer = $&returned)" ++
            "\n    second ::= _execution_start(.offer = ~returned, .ffi = $&ffi, .inline_run = 1)\n    abort", .diagnostic = "execution requires a matching live witness and storage authority" },
        .{ .name = "worker_request", .body = request ++ refuse ++ "\n    number = 4\n    other = 5", .diagnostic = null },
        .{ .name = "worker_wrapped_offer", .body = submission ++ "\n    envelope: Envelope = (.packet = $&packet, .offer = ~receipt)\n    returned ::= unwrap_offer(~envelope)" ++ refuse ++ "\n    number = 4", .diagnostic = null },
        .{ .name = "worker_wrong_snapshot", .body = request ++ other_packet ++
            "\n    discard_request(lend_packet($&another))\n    number = 4\n    abort", .diagnostic = "authority to write this storage" },
        .{ .name = "worker_request_pending", .body = request ++ "\n    number = 4\n    abort", .diagnostic = "authority to write this storage" },
        .{ .name = "worker_request_reuse", .body = request ++ "\n    second ::= forward_request(~request)\n    abort", .diagnostic = "cannot move a value from an empty slot" },
        .{ .name = "worker_packet_pending", .body = "copy :: LoanPacket = packet\n    " ++ request ++ "\n    packet = copy\n    abort", .diagnostic = "authority to write this storage" },
        .{ .name = "worker_replace_packet", .body = "copy :: LoanPacket = packet\n    " ++ submission ++ "\n    receipt._input = erase_mutable_reference#(LoanPacket)(.base = $&copy)\n    abort", .diagnostic = "cannot replace part of an execution witness" },
        .{ .name = "worker_replace_entry", .body = submission ++ "\n    receipt._entry = receipt._entry\n    abort", .diagnostic = "cannot replace part of an execution witness" },
        .{ .name = "worker_replace_layout", .body = submission ++ "\n    receipt._layout._input_size = 0\n    abort", .diagnostic = "cannot replace part of an execution witness" },
        .{ .name = "worker_borrow_layout", .body = submission ++ "\n    layout ::= $&receipt._layout\n    abort", .diagnostic = "cannot replace part of an execution witness" },
        .{ .name = "worker_direct", .body = submission ++ "\n    abort", .diagnostic = null },
        .{ .name = "worker_escape", .body = submission ++ "\n    escaped := _TaskEntry(.function = loan_worker)\n    abort", .diagnostic = "worker input without a verified execution handoff" },
        .{ .name = "worker_conflict", .body = submission ++ "\n    number = 4\n    abort", .diagnostic = "authority to write this storage" },
    };
    for (cases) |case| {
        const program = try std.mem.replaceOwned(u8, a, bound, submission, case.body);
        defer a.free(program);
        file.code = program;
        defer file.code = original;
        _ = try environment.check(.{
            .name = case.name,
            .files = &.{.{ .path = "main.rg", .code = "main := () -> () { loan_entry() }" }},
            .diagnostic = if (case.diagnostic) |message| .{ .origin = .bundled_core, .message = message } else null,
        });
    }
    inline for (.{ source, read_other, abort_after_read }, 0..) |variant, version| {
        file.code = variant;
        _ = try environment.check(.{
            .name = "worker_loan",
            .files = &.{.{ .path = "main.rg", .code = "main := () -> () { loan_entry() }" }},
            .diagnostic = .{ .origin = .bundled_core, .message = "worker input without a verified execution handoff" },
            .check_graph = struct {
                fn check(graph: *const @import("global/graph.zig").GlobalSemanticGraph) !void {
                    var publisher = FunctionEffects.Publisher.init(std.testing.allocator, graph);
                    defer publisher.deinit();
                    for (graph.functions.items, 0..) |function, id| {
                        if (function.body == null or !std.mem.eql(u8, graph.text(graph.declarationSourceName(function.declaration)), "lend_packet")) continue;
                        const flow = try publisher.inferFlow(@enumFromInt(id));
                        const Effect = @import("safety/effect_summary.zig").EffectSummary;
                        const alloc = std.testing.allocator;
                        const effect = for (flow.effects.effects.items) |*candidate| {
                            if (candidate.has_normal_exit) break candidate;
                        } else return error.MissingNormalExit;
                        const mapping = try alloc.alloc(u32, effect.ports.len);
                        defer alloc.free(mapping);
                        const entry = try alloc.alloc(Effect.Value, mapping.len);
                        defer alloc.free(entry);
                        const exit = try alloc.alloc(Effect.Value, mapping.len);
                        defer alloc.free(exit);
                        const receipt = for (flow.outputs, flow.inputs.len..) |port, i| {
                            if (port.property.kind == .execution_receipt) break i;
                        } else return error.MissingReceipt;
                        const Scenario = enum { valid, empty, alias, pending, expired, denied, packet_pending, packet_denied };
                        for (std.enums.values(Scenario)) |scenario| {
                            for (effect.ports, 0..) |property, i| {
                                const field = i < flow.inputs.len and flow.inputs[i].projections.len != 0;
                                mapping[i] = if (field and scenario == .alias) 1 else property.region;
                                entry[i] = switch (property.kind) {
                                    .execution_receipt => .absent_receipt,
                                    .generation, .generation_snapshot => .{ .generation = .{ .invocation = 0, .name = if (scenario == .expired and field and property.kind == .generation_snapshot) 99 else mapping[i] } },
                                    .custody, .value_custody => .{ .custody = null },
                                    .value_occupied => .{ .boolean = false },
                                    .occupancy => .{ .boolean = !field or scenario == .alias or (scenario != .empty and flow.inputs[i].projections[1].field == 1) },
                                    .authority, .read_authority, .backing_valid => .{ .boolean = !(scenario == (if (field) Scenario.denied else Scenario.packet_denied) and property.kind == .authority) },
                                    else => return error.UnexpectedLoanPort,
                                };
                            }
                            const Instruction = @import("safety/effect_instruction.zig").Instruction;
                            if (scenario == .pending or scenario == .packet_pending) {
                                // Suspend the actual place with a different token before
                                // composing the offer. Keep the new receipt slot vacant.
                                const Property = @import("safety/effect_instruction.zig").Property;
                                const region = for (flow.inputs) |port| {
                                    if (port.property.kind == .authority and
                                        (port.projections.len != 0) == (scenario == .pending)) break port.property.region;
                                } else return error.MissingCapture;
                                const other = Property{ .region = Property.lexicalRegion(777), .kind = .execution_receipt };
                                const ports = try std.mem.concat(alloc, Property, &.{ effect.ports, &.{other} });
                                defer alloc.free(ports);
                                const denied = @as(@import("safety/effect_instruction.zig").DiagnosticId, @enumFromInt(0));
                                var before: Instruction.Cursor = .{ .remaining = &.{
                                    try Instruction.executionLoan(.exclusive, region, other, .completed, .lend, denied),
                                } };
                                var prior = try Effect.publishInstructions(alloc, ports, &before);
                                defer prior.deinit(alloc);
                                const binding = try alloc.alloc(u32, mapping.len);
                                defer alloc.free(binding);
                                for (binding, 0..) |*coordinate, i| coordinate.* = @intCast(i);
                                var conflict = try prior.thenBound(alloc, effect, binding);
                                defer conflict.deinit(alloc);
                                const locations = try std.mem.concat(alloc, u32, &.{ mapping, &.{other.region} });
                                defer alloc.free(locations);
                                const inputs = try std.mem.concat(alloc, Effect.Value, &.{ entry, &.{.{ .acquisition_receipt = .{ .invocation = 0, .name = 7 } }} });
                                defer alloc.free(inputs);
                                const failed = conflict.checkEntry(locations, inputs, 1, null);
                                try std.testing.expect(failed == .failure);
                                try std.testing.expectEqual(FunctionEffects.DiagnosticSite.execution_required_step, flow.diagnostic_sites[@intFromEnum(failed.failure)].step);
                                continue;
                            }
                            const outcome = try effect.executeChecked(alloc, mapping, entry, exit, 1);
                            if (scenario != .valid and !(scenario == .empty and version == 0)) {
                                try std.testing.expect(outcome == .failure);
                                if (scenario == .empty) try std.testing.expectEqual(FunctionEffects.DiagnosticSite.read_occupancy_step, flow.diagnostic_sites[@intFromEnum(outcome.failure)].step);
                                continue;
                            }
                            try std.testing.expect(outcome == .normal);
                            try std.testing.expect(exit[receipt] == .acquisition_receipt);
                            const worker = exit[receipt].acquisition_receipt.worker orelse return error.MissingWorkerIdentity;
                            try std.testing.expectEqualStrings("loan_worker", graph.text(graph.declarationSourceName(graph.function(worker).declaration)));
                            var suspended: usize = 0;
                            for (flow.inputs, 0..) |port, i| {
                                switch (port.property.kind) {
                                    .authority => {
                                        try std.testing.expect(!exit[i].boolean);
                                        suspended += 1;
                                    },
                                    .read_authority => try std.testing.expectEqual(port.projections.len == 0, exit[i].boolean),
                                    else => try std.testing.expectEqualDeep(entry[i], exit[i]),
                                }
                            }
                            try std.testing.expectEqual(3, suspended);
                            if (scenario != .valid) continue;
                            var actions: std.ArrayList(Instruction) = .empty;
                            defer actions.deinit(alloc);
                            const packet = flow.inputs[0].property.region;
                            const token = effect.ports[receipt];
                            const denied = @as(@import("safety/effect_instruction.zig").DiagnosticId, @enumFromInt(0));
                            // Compare with explicit restores at the typed boundary.
                            const require_copy = try Instruction.executionLoan(.read, packet, token, .copied, .require, denied);
                            try actions.append(alloc, require_copy);
                            try actions.append(alloc, Instruction.releaseLoan(token, .copied));
                            var copied = try effect.thenInstructions(alloc, actions.items);
                            defer copied.deinit(alloc);
                            try std.testing.expect(try copied.executeChecked(alloc, mapping, entry, exit, 1) == .normal);
                            try std.testing.expect(exit[receipt] == .acquisition_receipt);
                            for (flow.inputs, 0..) |port, i| {
                                if (port.projections.len == 0) {
                                    try std.testing.expectEqualDeep(entry[i], exit[i]);
                                } else switch (port.property.kind) {
                                    .authority, .read_authority => try std.testing.expect(!exit[i].boolean),
                                    else => try std.testing.expectEqualDeep(entry[i], exit[i]),
                                }
                            }
                            var repeated = try copied.thenInstructions(alloc, actions.items);
                            defer repeated.deinit(alloc);
                            try std.testing.expect(try repeated.executeChecked(alloc, mapping, entry, exit, 1) == .failure);
                            actions.clearRetainingCapacity();
                            const capture = for (flow.inputs) |port| {
                                if (port.property.kind == .authority and port.projections.len != 0) break port.property;
                            } else return error.MissingCapture;
                            try actions.append(alloc, try Instruction.executionLoan(.read, capture.region, token, .copied, .require, denied));
                            var swapped = try effect.thenInstructions(alloc, actions.items);
                            defer swapped.deinit(alloc);
                            try std.testing.expect(try swapped.executeChecked(alloc, mapping, entry, exit, 1) == .failure);
                            actions.clearRetainingCapacity();
                            try actions.append(alloc, require_copy);
                            try actions.append(alloc, Instruction.releaseLoan(token, .copied));
                            for (flow.inputs) |port| {
                                if (port.property.kind != .authority or port.projections.len == 0) continue;
                                try actions.append(alloc, try Instruction.executionLoan(.exclusive, port.property.region, token, .completed, .require, denied));
                            }
                            try actions.append(alloc, Instruction.releaseLoan(token, .completed));
                            try actions.append(alloc, .{ .operation = .{ .property = .{ .target = token, .action = .consume_receipt } }, .diagnostic = denied });
                            var refused = try effect.thenInstructions(alloc, actions.items);
                            defer refused.deinit(alloc);
                            try std.testing.expect(try refused.executeChecked(alloc, mapping, entry, exit, 1) == .normal);
                            try std.testing.expectEqualDeep(entry[0..flow.inputs.len], exit[0..flow.inputs.len]);
                            try std.testing.expect(exit[receipt] == .absent_receipt);
                            var late_refusal = try copied.thenInstructions(alloc, actions.items);
                            defer late_refusal.deinit(alloc);
                            try std.testing.expect(try late_refusal.executeChecked(alloc, mapping, entry, exit, 1) == .failure);
                        }
                        return;
                    }
                    return error.MissingLend;
                }
            }.check,
        });
    }
}

test "compositional indirect record writes publish the new observation and preserve saved copies" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\Item := (.value: Int32)
        \\implement Deinit#(Item) (.deinit = (.self: $&Item) -> () {})
        \\Holder := (.view: &Item)
        \\install := (.p: $&Holder, .x: &Item) -> () { p&= (.view = x) }
        \\forward := (.p: $&Holder, .x: &Item) -> () { install(p, x) }
        \\main := () -> (.status_code: Int32 = 0) {
        \\    x ::= Item(42)
        \\    a ::= Holder(&x)
        \\    saved ::= a.view
        \\    y ::= Item(13)
    ;
    inline for (.{ "install", "forward" }) |callee| {
        const call = prefix ++ "\n    " ++ callee ++ "($&a, &y)\n";
        try std.testing.expectEqual(@as(i128, 13), try environment.execute(.{
            .name = "record_write_" ++ callee,
            .files = &.{.{ .path = "main.rg", .code = call ++ "deinit($&x)\nstatus_code = a.view&.value\n}" }},
        }, .{}));
        inline for (.{ "deinit($&y)\nstatus_code = a.view&.value\n}", "deinit($&x)\nstatus_code = saved&.value\n}" }, 0..) |suffix, index| {
            _ = try environment.check(.{
                .name = std.fmt.comptimePrint("record_stale_{s}_{d}", .{ callee, index }),
                .files = &.{.{ .path = "main.rg", .code = call ++ suffix }},
                .diagnostic = .{ .message = "reference observes an expired storage generation", .marker = "value\n}" },
            });
        }
    }
}

test "compositional indirect record writes cannot leave a second view with stale contents" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\Item := (.value: Int32)
        \\implement Deinit#(Item) (.deinit = (.self: $&Item) -> () {})
        \\Holder := (.view: &Item)
        \\install := (.p: $&Holder, .x: &Item) -> () { p&= (.view = x) }
        \\read_after := (.p: $&Holder, .x: &Item, .q: &Holder) -> (.r: &Item) {
    ;
    const suffix =
        \\    r = q&.view
        \\}
        \\main := () -> (.status_code: Int32 = 0) {
        \\    x ::= Item(42)
        \\    a ::= Holder(&x)
        \\    y ::= Item(13)
    ;
    const end = "\nstatus_code = r&.value\n}";
    inline for (.{ "p&= (.view = x)", "install(p, x)" }, 0..) |write, index| {
        const setup = prefix ++ "\n" ++ write ++ "\n" ++ suffix ++ "\n";
        const alias = setup ++ "r ::= read_after($&a, &y, &a).r\n";
        const distinct = setup ++ "b ::= Holder(&x)\nr ::= read_after($&a, &y, &b).r\n";
        try std.testing.expectEqual(@as(i128, 42), try environment.execute(.{
            .name = std.fmt.comptimePrint("record_distinct_{d}", .{index}),
            .files = &.{.{ .path = "main.rg", .code = distinct ++ "deinit($&y)" ++ end }},
        }, .{}));
        try std.testing.expectEqual(@as(i128, 13), try environment.execute(.{
            .name = std.fmt.comptimePrint("record_alias_live_{d}", .{index}),
            .files = &.{.{ .path = "main.rg", .code = alias ++ "deinit($&x)" ++ end }},
        }, .{}));
        _ = try environment.check(.{
            .name = std.fmt.comptimePrint("record_alias_{d}", .{index}),
            .files = &.{.{ .path = "main.rg", .code = alias ++ "deinit($&y)" ++ end }},
            .diagnostic = .{ .message = "reference observes an expired storage generation" },
        });
    }
}

test "compositional standard streams retain the foreign capability through record initialization" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\main := () -> () {
        \\    ffi ::= ForeignFunctionInterface()
        \\    file ::= File(.ffi = $&ffi)
    ;
    _ = try environment.check(.{
        .name = "stream_initializers",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n" ++
            \\    init_stdin(.p = $&file, .ffi = $&ffi)
            \\    init_stdout(.p = $&file, .ffi = $&ffi)
            \\    init_stderr(.p = $&file, .ffi = $&ffi)
            \\}
        }},
    });
    _ = try environment.check(.{
        .name = "stream_missing_capability",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n" ++
            \\    missing :: ForeignFunctionInterface
            \\    init_stdin(.p = $&file, .ffi = $&missing)
            \\}
        }},
        .diagnostic = .{ .origin = .bundled_core, .marker = "_standard_stream(.descriptor = descriptor, .ffi = ffi)\n    _ = _close_File(.self = p)", .message = "cannot read an uninitialized value" },
    });
}

test "compositional projected result storage requires every sibling and preserves each referent" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\Item := (.value: Int32)
        \\implement Deinit#(Item) (.deinit = (.self: $&Item) -> () {})
        \\Cell := (.view: &Item)
        \\Pair := (.left: Cell, .right: Cell)
        \\put := (.destination: $&Cell, .value: &Item) -> () { destination&= (.view = value) }
        \\make := (.a: &Item, .b: &Item) -> (.result: Pair) {
        \\    put($&result.left, a)
    ;
    const caller =
        \\}
        \\main := () -> (.status_code: Int32 = 0) {
        \\    x ::= Item(42)
        \\    y ::= Item(13)
        \\    pair ::= make(&x, &y)
        \\    deinit($&x)
    ;
    const right = "\nstatus_code = pair.right.view&.value\n}";
    inline for (.{ "put($&result.right, b)", "result.right = Cell(b)", "result.right = Cell(a)\nput($&result.right, b)", "put($&result.right, a)\nresult.right = Cell(b)" }, 0..) |store, index| {
        const complete = prefix ++ "\n" ++ store ++ "\n" ++ caller;
        try std.testing.expectEqual(@as(i128, 13), try environment.execute(.{
            .name = std.fmt.comptimePrint("projected_live_{d}", .{index}),
            .files = &.{.{ .path = "main.rg", .code = complete ++ right }},
        }, .{}));
        _ = try environment.check(.{
            .name = std.fmt.comptimePrint("projected_stale_{d}", .{index}),
            .files = &.{.{ .path = "main.rg", .code = complete ++ "\nstatus_code = pair.left.view&.value\n}" }},
            .diagnostic = .{ .message = "reference observes an expired storage generation" },
        });
    }
    _ = try environment.check(.{
        .name = "projected_missing",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n" ++ caller ++ right }},
        .diagnostic = .{ .message = "cannot return a partially initialized result" },
    });
}

test "compositional nested results check each load before later construction" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\Cell := (.view: &Int32, .plain: Int32)
        \\Row := (.a: Cell, .b: Cell)
        \\Envelope := (.row: Row, .tail: Cell)
        \\discard := (.value: Cell) -> () {}
        \\put := (.destination: $&Cell, .value: &Int32) -> () {
        \\    destination&= (.view = value, .plain = 10)
        \\}
        \\make := (.a: &Int32, .b: &Int32) -> (.result: Envelope) {
    ;
    const suffix =
        \\    result.tail = Cell(a, 10)
        \\}
        \\main := () -> (.status_code: Int32 = 0) {
        \\    x :: Int32 = 1
        \\    y :: Int32 = 2
        \\    pair ::= make(&x, &y)
        \\    if pair.row.a.view& != 1 { abort }
        \\    if pair.tail.view& != 1 { abort }
        \\    status_code = pair.row.b.view& + pair.row.b.plain
        \\}
    ;
    const left = "\nput($&result.row.a, a)\n";
    const called = left ++ "put($&result.row.b, b)\n";
    const direct = "\nresult.row = Row(Cell(a, 10), Cell(b, 10))\n";
    const mixed = "\nresult.row = Row(Cell(a, 10), Cell(a, 11))\nput($&result.row.b, b)\n";
    inline for (.{ called, direct, mixed }, 0..) |stores, i| {
        try std.testing.expectEqual(@as(i128, 12), try environment.execute(.{
            .name = std.fmt.comptimePrint("nested_complete_{d}", .{i}),
            .files = &.{.{ .path = "main.rg", .code = prefix ++ stores ++ "discard(result.row.b)\n" ++ suffix }},
        }, .{}));
    }
    inline for (.{ "\ndiscard(result.row.b)", "\nresult.tail = Cell(result.row.b.view, 11)", "\nif result.row.b.plain == 0 { abort }" }, 0..) |load, i| {
        inline for (.{ called, direct }, 0..) |stores, j| {
            _ = try environment.check(.{
                .name = std.fmt.comptimePrint("nested_early_{d}_{d}", .{ i, j }),
                .files = &.{.{ .path = "main.rg", .code = prefix ++ load ++ stores ++ suffix }},
                .diagnostic = .{ .message = "cannot read an uninitialized value" },
            });
        }
    }
    _ = try environment.check(.{
        .name = "nested_incomplete",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ left ++ "result.row.b.view = b\n" ++ suffix }},
        .diagnostic = .{ .message = "cannot return a partially initialized result" },
    });
}

test "compositional decisions preserve shared storage checks across argument evaluation" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\Cell := (.number: Int32)
        \\implement ConcurrentAlias#(Cell) ()
        \\check := (.flag: Bool, .p: $&Cell) -> () {
    ;
    const caller =
        \\}
        \\main := () -> () {
        \\    n :: Int32 = 0
        \\    cell ::= Cell(1)
        \\    saved ::= $&cell
        \\    shared ::= $$&cell
    ;
    inline for (.{
        .{ "inline", "", "n == 1" },
        .{ "named", "decision ::= n == 1\n", "decision" },
    }) |route| {
        const suffix = "\n" ++ caller ++ "\n" ++ route[1] ++ "check(.flag = " ++ route[2] ++ ", .p = saved)\n}";
        _ = try environment.check(.{
            .name = route[0] ++ "_decision_correlated",
            .files = &.{.{ .path = "main.rg", .code = prefix ++ "\nif flag { if flag {} else { p&.number = 5 } }" ++ suffix }},
        });
        inline for (.{ "if flag { ", "if flag {} else { " }, 0..) |branch, i| {
            _ = try environment.check(.{
                .name = route[0] ++ (if (i == 0) "_decision_true" else "_decision_false"),
                .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n" ++ branch ++ "p&.number = 5 }" ++ suffix }},
                .diagnostic = .{ .message = "reference observes an expired storage generation", .marker = "p&.number" },
            });
        }
    }
    _ = try environment.check(.{
        .name = "decision_reads_expired_operand",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n" ++ caller ++ "\ncheck(.flag = saved&.number == 1, .p = saved)\n}" }},
        .diagnostic = .{ .message = "reference observes an expired storage generation" },
    });
}

test "compositional recovery consumes sharing and cannot revive an earlier grant" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\Cell := (.value: Int32)
        \\implement ConcurrentAlias#(Cell) ()
        \\main := () -> () {
        \\    cell ::= Cell(1)
        \\    shared ::= $$&cell
        \\    recover_ordinary(.owner = $&cell)
        \\
    ;
    _ = try environment.check(.{
        .name = "repeated_recovery",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "    recover_ordinary(.owner = $&cell)\n}" }},
        .diagnostic = .{ .message = "recovery requires concurrently shared storage", .marker = "recover_ordinary(.owner = $&cell)\n}" },
    });
}

test "compositional Virtual submission proves the selected footprint before erasure" {
    const a = std.testing.allocator;
    var environment = try Environment.init(a, std.testing.io);
    defer environment.deinit();
    const source =
        \\Scheduler := (.ffi: $&ForeignFunctionInterface, .count: $&Int32)
        \\implement Executor#(Scheduler) (
        \\    .state = region(self, self.count)
        \\    .submit = (.self: $&Scheduler, .request: TaskRequest) -> (
        \\        .result: Errable#(TaskReceipt, (..task_start_failed))
        \\    ) {
        \\        pending ::= ~request
        \\        if self&.count& == 0 {
        \\            result = ..error(.reason = ..task_start_failed)
        \\            return
        \\        }
        \\        result = execute_inline(.request = ~pending, .ffi = self&.ffi)
        \\    }
        \\)
        \\main := () -> () {
        \\    ffi ::= ForeignFunctionInterface()
        \\    count :: Int32 = 1
        \\    provider :: Scheduler = (.ffi = $&ffi, .count = $&count)
        \\    handle ::= Virtual#(Executor)($&provider)
        \\}
    ;
    _ = try environment.check(.{ .name = "bounded_submission", .files = &.{.{ .path = "main.rg", .code = source }} });
    const unmapped = try std.mem.replaceOwned(u8, a, source, "region(self, self.count)", "region(self)");
    defer a.free(unmapped);
    _ = try environment.check(.{
        .name = "hidden_submission_access",
        .files = &.{.{ .path = "main.rg", .code = unmapped }},
        .diagnostic = .{ .message = "cannot prove its declared access bounds" },
    });
}

test "compositional Virtual completion checks the rejected request, not another input" {
    const a = std.testing.allocator;
    var environment = try Environment.init(a, std.testing.io);
    defer environment.deinit();
    const source =
        \\Sink := (.value: Int32)
        \\Select#(.T: Type): Contract = (
        \\    .select: (.self: &T, .first: TaskRequest, .second: TaskRequest) -> (.result: TaskRequest) where {
        \\        transfers(result, second)
        \\        completes_execution(first)
        \\    }
        \\)
        \\reject := (.offer: TaskRequest) -> () { pending ::= ~offer }
        \\implement Select#(Sink) (
        \\    .select = (.self: &Sink, .first: TaskRequest, .second: TaskRequest) -> (.result: TaskRequest) {
        \\        reject(~first)
        \\        result = ~second
        \\    }
        \\)
        \\main := () -> () {
        \\    sink ::= Sink(1)
        \\    handle ::= Virtual#(Select)(&sink)
        \\}
    ;
    _ = try environment.check(.{ .name = "virtual_refusal", .files = &.{.{ .path = "main.rg", .code = source }} });
    const wrong = try std.mem.replaceOwned(u8, a, source, "completes_execution(first)", "completes_execution(second)");
    defer a.free(wrong);
    _ = try environment.check(.{
        .name = "virtual_wrong_refusal",
        .files = &.{.{ .path = "main.rg", .code = wrong }},
        .diagnostic = .{ .message = "cannot prove completes_execution" },
    });
}

test "compositional Virtual outcomes distinguish a returned offer from a discarded one" {
    const a = std.testing.allocator;
    var environment = try Environment.init(a, std.testing.io);
    defer environment.deinit();
    const source =
        \\Sink := (.keep: Bool)
        \\Box := (.offer: TaskRequest)
        \\Decision: Type = (..queued Box, ..refused)
        \\Select#(.T: Type): Contract = (
        \\    .select: (.self: &T, .item: TaskRequest) -> (.result: Decision) where {
        \\        on result ..queued { owns(result) carries_execution(result, item) }
        \\        on result ..refused { completes_execution(item) }
        \\    }
        \\)
        \\implement Select#(Sink) (
        \\    .select = (.self: &Sink, .item: TaskRequest) -> (.result: Decision) {
        \\        pending ::= ~item
        \\        if self&.keep { result = ..queued(.offer = ~pending) return }
        \\        result = ..refused
        \\    }
        \\)
        \\main := () -> () {
        \\    sink ::= Sink(true)
        \\    handle ::= Virtual#(Select)(&sink)
        \\}
    ;
    _ = try environment.check(.{ .name = "virtual_conditional_refusal", .files = &.{.{ .path = "main.rg", .code = source }} });
    const wrong = try std.mem.replaceOwned(u8, a, source, "carries_execution(result, item)", "completes_execution(item)");
    defer a.free(wrong);
    _ = try environment.check(.{
        .name = "virtual_wrong_outcome",
        .files = &.{.{ .path = "main.rg", .code = wrong }},
        .diagnostic = .{ .message = "cannot prove completes_execution" },
    });
}

test "compositional Virtual execution requires the declared receipt identity" {
    const a = std.testing.allocator;
    var environment = try Environment.init(a, std.testing.io);
    defer environment.deinit();
    const file = for (environment.core.items) |*candidate| {
        if (std.mem.endsWith(u8, candidate.path, "/memory/execution_access.rg")) break candidate;
    } else return error.MissingExecutionAccess;
    const original = file.code;
    const source = try std.mem.concat(a, u8, &.{ original, "\nExecutionEnvelope := (.access: _ExecutionReceipt)\n" });
    defer a.free(source);
    file.code = source;
    defer file.code = original;
    const valid =
        \\Cell := (.number: Int32)
        \\Relay#(.T: Type): Contract = (
        \\    .relay: (.self: &T, .item: ExecutionEnvelope, .other: ExecutionEnvelope) -> (.result: ExecutionEnvelope, .rest: ExecutionEnvelope) where {
        \\        transfers(result, item)
        \\        transfers(rest, other)
        \\        carries_execution(result, item)
        \\    }
        \\)
        \\forward := (.input: ExecutionEnvelope) -> (.output: ExecutionEnvelope) { output = ~input }
        \\implement Relay#(Cell) (
        \\    .relay = (.self: &Cell, .item: ExecutionEnvelope, .other: ExecutionEnvelope) -> (.result: ExecutionEnvelope, .rest: ExecutionEnvelope) {
        \\        result = forward(~item)
        \\        rest = forward(~other)
        \\    }
        \\)
        \\main := () -> () {
        \\    cell ::= Cell(1)
        \\    handle ::= Virtual#(Relay)(&cell)
        \\}
    ;
    _ = try environment.check(.{ .name = "virtual_execution", .files = &.{.{ .path = "main.rg", .code = valid }} });
    const wrong = try std.mem.replaceOwned(u8, a, valid, "carries_execution(result, item)", "carries_execution(result, other)");
    defer a.free(wrong);
    _ = try environment.check(.{
        .name = "virtual_execution_wrong",
        .files = &.{.{ .path = "main.rg", .code = wrong }},
        .diagnostic = .{ .message = "cannot prove carries_execution" },
    });
    const choice = try std.mem.concat(a, u8, &.{ original, "\nExecutionEnvelope: Type = (..queued _ExecutionReceipt, ..idle)\n" });
    defer a.free(choice);
    file.code = choice;
    _ = try environment.check(.{
        .name = "virtual_execution_optional_without_guard",
        .files = &.{.{ .path = "main.rg", .code = valid }},
        .diagnostic = .{ .message = "cannot prove carries_execution" },
    });
    const guarded = try std.mem.replaceOwned(u8, a, valid, "carries_execution(result, item)", "on result ..queued { carries_execution(result, item) }");
    defer a.free(guarded);
    _ = try environment.check(.{ .name = "virtual_execution_guarded", .files = &.{.{ .path = "main.rg", .code = guarded }} });
    const idle = try std.mem.replaceOwned(u8, a, guarded, "on result ..queued", "on result ..idle");
    defer a.free(idle);
    _ = try environment.check(.{
        .name = "virtual_execution_idle",
        .files = &.{.{ .path = "main.rg", .code = idle }},
        .diagnostic = .{ .message = "cannot prove carries_execution" },
    });
}

test "compositional field conditions check the load and both possible successors" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\Flag := (.ready: Bool)
        \\main := () -> (.status_code: Int32) {
    ;
    const body =
        \\    view ::= &flag
        \\    value :: Int32 = 1
        \\    saved ::= &value
        \\    other :: Int32
        \\    relocate($&value, $&other)
    ;
    inline for (.{ "saved&", "0" }, .{ "0", "saved&" }, .{ "true", "false" }) |yes, no, ready| {
        _ = try environment.check(.{
            .name = "field_" ++ ready,
            .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n    flag :: Flag = (.ready = " ++ ready ++ ")\n" ++ body ++
                "\n    if view&.ready { status_code = " ++ yes ++ " } else { status_code = " ++ no ++ " }\n}" }},
            .diagnostic = .{ .message = "reference observes an expired storage generation", .marker = "& }" },
        });
    }
    _ = try environment.check(.{
        .name = "field_condition_expired",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n" ++
            \\    flag :: Flag = (.ready = true)
            \\    view ::= &flag
            \\    other :: Flag
            \\    relocate($&flag, $&other)
            \\    if view&.ready { status_code = 1 } else { status_code = 0 }
            \\}
        }},
        .diagnostic = .{ .message = "reference observes an expired storage generation", .marker = "ready { status_code" },
    });
}
test "compositional assembly keeps both captures across erasure and payload extraction" {
    var environment = try Environment.init(std.testing.allocator, std.testing.io);
    defer environment.deinit();
    const prefix =
        \\Item := (.counter: $&Int32, .weight: Int32)
        \\implement Deinit#(Item) (
        \\    .deinit = (.self: $&Item) -> () {
        \\        self&.counter& = self&.counter& + self&.weight
        \\    }
        \\)
        \\Pair := (.left: Item, .right: Item)
        \\forward := (.x: Item) -> (.r: Item) { r = ~x }
        \\pack := (.one: Item, .two: Item) -> (.r: Pair) {
        \\    r = (.right = forward(~two), .left = forward(~one))
        \\}
        \\Relay#(.T: Type): Contract = (
        \\    .relay: (.self: &T, .item: Pair) -> (.r: Pair) where {
        \\        transfers(r, item)
        \\        no_access()
        \\    }
        \\)
        \\Cell := (.number: Int32)
        \\Other := (.flag: Bool)
        \\implement Relay#(Cell) (.relay = (.self: &Cell, .item: Pair) -> (.r: Pair) { r = ~item })
        \\implement Relay#(Other) (.relay = (.self: &Other, .item: Pair) -> (.r: Pair) { r = ~item })
        \\Attempt: Type = (..ok Pair, ..error)
        \\issue := (.handle: Virtual#(Relay), .pair: Pair) -> (.r: Attempt) {
        \\    r = ..ok relay(&handle, ~pair)
        \\}
        \\main := () -> (.status_code: Int32 = 0) {
        \\    p :: Int32 = 0
        \\    q :: Int32 = 0
        \\    temp :: Int32
        \\    cell ::= Cell(1)
        \\    handle ::= Virtual#(Relay)(&cell)
        \\    other ::= Other(false)
        \\    second ::= Virtual#(Relay)(&other)
        \\    a :: Item = (.counter = $&p, .weight = 1)
        \\    b :: Item = (.counter = $&q, .weight = 10)
        \\    attempt ::= issue(handle, pack(~a, ~b))
        \\    match attempt {
        \\        ..error { abort }
        \\        ..ok ~batch {
        \\            selected ::= ~batch.left
    ;
    const close = "\n        }\n    }\n";
    const drop = "\n            deinit(.self = $&selected)";
    const ok = prefix ++ drop ++ "\n            if p != 1 { abort }\n            if q != 0 { abort }" ++ close ++
        "    if p != 1 { abort }\n    if q != 10 { abort }\n}";
    try std.testing.expectEqual(@as(i128, 0), try environment.execute(.{
        .name = "erased_pair",
        .files = &.{.{ .path = "main.rg", .code = ok }},
    }, .{}));
    inline for (.{ "\n            relocate($&p, $&temp)" ++ drop, drop ++ "\n            relocate($&q, $&temp)" }, 0..) |retire, index| {
        _ = try environment.check(.{
            .name = std.fmt.comptimePrint("erased_pair_expired_{d}", .{index}),
            .files = &.{.{ .path = "main.rg", .code = prefix ++ retire ++ close ++ "}" }},
            .diagnostic = .{ .message = "reference observes an expired storage generation", .marker = "self&.counter& =" },
        });
    }
}
