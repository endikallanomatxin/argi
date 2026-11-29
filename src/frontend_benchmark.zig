const std = @import("std");
const sf = @import("1_base/source_files.zig");
const diag = @import("1_base/diagnostic.zig");
const frontend = @import("0_commands/frontend_pipeline.zig");
const ModuleCache = frontend.cache.ModuleCache;

const Sample = struct {
    total: u64 = 0,
    tokenizing: u64 = 0,
    syntaxing: u64 = 0,
    module: u64 = 0,
    global: u64 = 0,
    safety: u64 = 0,
    hits: usize = 0,
    misses: usize = 0,
};

fn measure(io: std.Io, files: []const sf.SourceFile, session: ?*ModuleCache, edit: ?usize, revision: usize, jobs: usize) !Sample {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const inputs = try allocator.dupe(sf.SourceFile, files);
    if (edit) |index| inputs[index].code = try std.fmt.allocPrint(allocator, "{s}\n-- benchmark revision {d}\n", .{ inputs[index].code, revision });
    var diagnostics = try diag.Diagnostics.init(&allocator, inputs);
    defer diagnostics.deinit();
    var pipeline = frontend.FrontendPipeline.init(allocator, io, &diagnostics, .{
        .collect_stats = true,
        .module_jobs = jobs,
        .module_cache = session,
    });
    defer pipeline.deinit();
    const start = std.Io.Timestamp.now(io, .boot).nanoseconds;
    _ = pipeline.semantizeGlobalFiles(inputs) catch |err| {
        try diagnostics.dump();
        return err;
    };
    return .{
        .total = @intCast(std.Io.Timestamp.now(io, .boot).nanoseconds - start),
        .tokenizing = pipeline.tokenizing_ns,
        .syntaxing = pipeline.syntaxing_ns,
        .module = pipeline.module_semantizing_ns,
        .global = pipeline.global_semantic_ns,
        .safety = pipeline.safety_ns,
        .hits = pipeline.module_cache_hits,
        .misses = pipeline.module_cache_misses,
    };
}

fn milliseconds(ns: u64, iterations: usize) f64 {
    return @as(f64, @floatFromInt(ns)) / @as(f64, @floatFromInt(iterations)) / 1_000_000;
}

fn benchmark(io: std.Io, files: []const sf.SourceFile, name: []const u8, edit: ?usize, iterations: usize, reuse: bool, jobs: usize) !void {
    var session = ModuleCache.init(std.heap.page_allocator, .{});
    defer session.deinit();
    const cache = if (reuse) &session else null;
    // Prime both paths before timing to avoid mixing initial process/LLVM setup
    // with steady-state rebuilds. A cold session is reported separately.
    _ = try measure(io, files, cache, null, 0, jobs);
    var totals: Sample = .{};
    for (0..iterations) |index| {
        const sample = try measure(io, files, cache, edit, index, jobs);
        inline for (std.meta.fields(Sample)) |field| @field(totals, field.name) += @field(sample, field.name);
    }
    std.debug.print("{s},{s},{d:.3},{d:.3},{d:.3},{d:.3},{d:.3},{d:.3},{d},{d},{d:.2}\n", .{
        name,                                                            if (reuse) @as([]const u8, "reuse") else "clean",
        milliseconds(totals.total, iterations),                          milliseconds(totals.tokenizing, iterations),
        milliseconds(totals.syntaxing, iterations),                      milliseconds(totals.module, iterations),
        milliseconds(totals.global, iterations),                         milliseconds(totals.safety, iterations),
        totals.hits / iterations,                                        totals.misses / iterations,
        @as(f64, @floatFromInt(session.retained_bytes)) / (1024 * 1024),
    });
}

// Measure the shapes that a replacement call binder must handle. This
// samples inference before temporal body feedback and measures static rows.
fn measureSafetyFootprint(io: std.Io, allocator: std.mem.Allocator, files: []const sf.SourceFile, jobs: usize) !void {
    var diagnostics = try diag.Diagnostics.init(&allocator, files);
    defer diagnostics.deinit();
    var pipeline = frontend.FrontendPipeline.init(allocator, io, &diagnostics, .{ .module_jobs = jobs });
    defer pipeline.deinit();
    const checked = if (pipeline.semantizeGlobalFiles(files)) |_| true else |err| blk: {
        try diagnostics.dump();
        if (err != error.Reported or pipeline.safety_ctx == null) return err;
        break :blk false;
    };
    const graph = &pipeline.global_graph.?;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var engine = @import("4_semantics/safety/summaries.zig").Engine.init(arena.allocator());
    defer engine.deinit();
    var inference = @import("4_semantics/safety/summary_infer.zig").Infer.init(arena.allocator(), graph, &engine);
    defer inference.deinit();
    inference.scratch_allocator = allocator;
    inference.unit = if (pipeline.global_unit) |*unit| unit else null;
    try inference.inferSafetySummariesFixedPoint();

    const Counts = struct {
        summaries: usize = 0,
        unknown_access: usize = 0,
        explicit_reference: usize = 0,
        root_input: usize = 0,
        projected_storage: usize = 0,
        through_reference: usize = 0,
        domain: usize = 0,
        dispatch_or_backing: usize = 0,
        global_access: usize = 0,
        guarded: usize = 0,
        post_states: usize = 0,
        opaque_effects: usize = 0,
    };
    var counts: Counts = .{};
    var iterator = engine.summaries.iterator();
    while (iterator.next()) |row| {
        const function = graph.function(row.key_ptr.*);
        if (function.body == null or function.safety_primitive != .none) continue;
        const summary = row.value_ptr;
        counts.summaries += 1;
        counts.unknown_access += @intFromBool(summary.unknown_access);
        counts.global_access += summary.global_accesses.len;
        counts.guarded += summary.guarded_effects.len;
        counts.post_states += summary.input_post_states.len;
        counts.opaque_effects += summary.opaque_storage_effects.len;
        for (summary.input_accesses) |access| {
            const path = access.target.projections;
            if (access.backing or access.virtual_method != null or access.execution_output_path != null) {
                counts.dispatch_or_backing += 1;
            } else if (access.target.storage_domain != null) {
                counts.domain += 1;
            } else if (path.len == 0) {
                counts.root_input += 1;
            } else scan: {
                for (path, 0..) |projection, index| {
                    if (projection == .dereference) {
                        if (index + 1 == path.len) counts.explicit_reference += 1 else counts.through_reference += 1;
                        break :scan;
                    }
                }
                counts.projected_storage += 1;
            }
        }
    }
    std.debug.print("baseline_checked={any}\n", .{checked});
    inline for (std.meta.fields(Counts)) |field| {
        std.debug.print("{s}={d}\n", .{ field.name, @field(counts, field.name) });
    }
}

pub fn main(init: std.process.Init) !void {
    var allocator = init.arena.allocator();
    const args = try init.minimal.args.toSlice(allocator);
    if (args.len < 2 or args.len > 4) {
        std.debug.print("Usage: zig build benchmark-frontend -- <module-directory> [iterations|--safety-footprint] [frontend-jobs]\n", .{});
        return error.InvalidArguments;
    }
    const footprint = args.len >= 3 and std.mem.eql(u8, args[2], "--safety-footprint");
    const iterations = if (args.len >= 3 and !footprint) try std.fmt.parseInt(usize, args[2], 10) else 10;
    if (iterations == 0) return error.InvalidArguments;
    const policy: @import("0_commands/frontend_jobs.zig").Jobs = if (args.len == 4) try @import("0_commands/frontend_jobs.zig").Jobs.parse(args[3]) else .auto;
    const jobs = policy.resolve();
    std.debug.print("Frontend jobs: {d}\n", .{jobs});
    const dir = try std.fs.path.resolve(allocator, &.{args[1]});
    const files = try sf.collectModule(&allocator, init.io, "core", dir);
    if (footprint) return measureSafetyFootprint(init.io, allocator, files.items, jobs);
    var local: ?usize = null;
    var imported: ?usize = null;
    var core: ?usize = null;
    for (files.items, 0..) |file, index| {
        if (file.origin == .bundled_core) {
            if (core == null) core = index;
        } else if (std.mem.eql(u8, std.fs.path.dirname(file.path) orelse ".", dir)) {
            if (local == null) local = index;
        } else if (imported == null) imported = index;
    }
    var cold = ModuleCache.init(std.heap.page_allocator, .{});
    defer cold.deinit();
    const sample = try measure(init.io, files.items, &cold, null, 0, jobs);
    std.debug.print("Cold session: {d:.3} ms, {d} modules, {d:.2} MiB retained\n", .{
        milliseconds(sample.total, 1),                                cold.entries.items.len,
        @as(f64, @floatFromInt(cold.retained_bytes)) / (1024 * 1024),
    });
    std.debug.print("scenario,mode,frontend_ms,tokenizing_ms,syntaxing_ms,module_ms,global_ms,safety_ms,hits,misses,retained_MiB\n", .{});
    for ([_][]const u8{ "unchanged", "local_edit", "import_edit", "core_edit" }, [_]?usize{ null, local, imported, core }, 0..) |name, edit, index| {
        if (index != 0 and edit == null) continue;
        try benchmark(init.io, files.items, name, edit, iterations, false, jobs);
        try benchmark(init.io, files.items, name, edit, iterations, true, jobs);
    }
}
