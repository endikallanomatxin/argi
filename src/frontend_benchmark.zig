const std = @import("std");
const sf = @import("1_base/source_files.zig");
const diag = @import("1_base/diagnostic.zig");
const frontend = @import("0_commands/frontend_pipeline.zig");
const ModuleCache = frontend.cache.ModuleCache;

const Module = struct {
    files: []const sf.SourceFile,
    directory: []const u8,
    jobs: usize,

    fn options(self: Module, safety_allocator: std.mem.Allocator) frontend.FrontendPipeline.Options {
        return .{
            .module_jobs = self.jobs,
            .entry_module_dir = self.directory,
            .safety_allocator = safety_allocator,
        };
    }
};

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

fn measure(io: std.Io, module: Module, session: ?*ModuleCache, edit: ?usize, revision: usize) !Sample {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const inputs = try allocator.dupe(sf.SourceFile, module.files);
    if (edit) |index| inputs[index].code = try std.fmt.allocPrint(allocator, "{s}\n-- benchmark revision {d}\n", .{ inputs[index].code, revision });
    var diagnostics = try diag.Diagnostics.init(&allocator, inputs);
    defer diagnostics.deinit();
    var options = module.options(std.heap.smp_allocator);
    options.collect_stats = true;
    options.module_cache = session;
    var pipeline = frontend.FrontendPipeline.init(allocator, io, &diagnostics, options);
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

fn benchmark(io: std.Io, module: Module, name: []const u8, edit: ?usize, iterations: usize, reuse: bool) !void {
    var session = ModuleCache.init(std.heap.page_allocator, .{});
    defer session.deinit();
    const cache = if (reuse) &session else null;
    // Prime both paths before timing to avoid mixing initial process/LLVM setup
    // with steady-state rebuilds. A cold session is reported separately.
    _ = try measure(io, module, cache, null, 0);
    var totals: Sample = .{};
    for (0..iterations) |index| {
        const sample = try measure(io, module, cache, edit, index);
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

// Read exactly the summaries produced by this invocation, including the
// partial cache on a reported failure. Re-running inference changes both
// the workload and the set of declarations reached by the checker.
const SafetyReport = enum { footprint, effect_dags };

fn measureSafety(io: std.Io, allocator: std.mem.Allocator, module: Module, report: SafetyReport) !void {
    var diagnostics = try diag.Diagnostics.init(&allocator, module.files);
    defer diagnostics.deinit();
    const AllocationCounter = @import("1_base/profile.zig").AllocationCounter;
    var requested_bytes: u64 = 0;
    var live_bytes: AllocationCounter.LiveBytes = .{};
    var counter: AllocationCounter = .{
        .child = allocator,
        .requested_bytes = &requested_bytes,
        .live = &live_bytes,
    };
    var pipeline = frontend.FrontendPipeline.init(allocator, io, &diagnostics, module.options(counter.allocator()));
    defer std.debug.assert(live_bytes.current == 0);
    defer pipeline.deinit();
    const start = std.Io.Timestamp.now(io, .boot).nanoseconds;
    const checked = if (pipeline.semantizeGlobalFiles(module.files)) |_| true else |err| blk: {
        try diagnostics.dump();
        if (err != error.Reported or pipeline.safety_ctx == null) return err;
        break :blk false;
    };
    const graph = &pipeline.global_graph.?;
    const checker = &pipeline.safety_ctx.?;
    std.debug.print("safety checked={any} frontend_us={d} safety_us={d} requested_bytes={d} peak_live_bytes={d} retained_bytes={d}\n", .{
        checked,
        @divTrunc(std.Io.Timestamp.now(io, .boot).nanoseconds - start, 1000),
        pipeline.safety_ns / 1000,
        requested_bytes,
        live_bytes.peak,
        live_bytes.current,
    });
    var published: usize = 0;
    var blocked: usize = 0;
    var alternatives: usize = 0;
    var nodes: usize = 0;
    var checks: usize = 0;
    var maximum_nodes: usize = 0;
    var maximum_alternatives: usize = 0;
    for (graph.functions.items, 0..) |function, index| {
        const entry = checker.publisher.flows.get(@enumFromInt(index)) orelse continue;
        const name = graph.text(graph.declarationSourceName(function.declaration));
        switch (entry) {
            .pending => return error.IncompletePublication,
            .unsupported => |failure| {
                blocked += 1;
                if (report == .effect_dags) std.debug.print("blocked id={d} function={s} cause={d} reason={s}\n", .{
                    index, name, @intFromEnum(failure.failure.function), @errorName(failure.reason),
                });
            },
            .published => |publication| {
                const effects = publication.effects.effects.items;
                var terms: usize = 0;
                var obligations: usize = 0;
                for (effects) |effect| {
                    terms += effect.nodes.items.len;
                    obligations += effect.checks.items.len;
                }
                published += 1;
                alternatives += effects.len;
                nodes += terms;
                checks += obligations;
                maximum_nodes = @max(maximum_nodes, terms);
                maximum_alternatives = @max(maximum_alternatives, effects.len);
                if (report == .effect_dags) std.debug.print("published id={d} function={s} inputs={d} outputs={d} alternatives={d} nodes={d} checks={d}\n", .{
                    index, name, publication.inputs.len, publication.outputs.len, effects.len, terms, obligations,
                });
            },
        }
    }
    std.debug.print("publications={d} blocked={d} alternatives={d} nodes={d} checks={d} max_nodes={d} max_alternatives={d}\n", .{
        published, blocked, alternatives, nodes, checks, maximum_nodes, maximum_alternatives,
    });
}

pub fn main(init: std.process.Init) !void {
    var allocator = init.arena.allocator();
    const args = try init.minimal.args.toSlice(allocator);
    if (args.len < 2 or args.len > 4) {
        std.debug.print("Usage: zig build benchmark-frontend -- <module-directory> [iterations|--safety-footprint|--effect-dags] [frontend-jobs]\n", .{});
        return error.InvalidArguments;
    }
    const report: ?SafetyReport = if (args.len < 3)
        null
    else if (std.mem.eql(u8, args[2], "--safety-footprint"))
        .footprint
    else if (std.mem.eql(u8, args[2], "--effect-dags"))
        .effect_dags
    else
        null;
    const iterations = if (args.len >= 3 and report == null) try std.fmt.parseInt(usize, args[2], 10) else 10;
    if (iterations == 0) return error.InvalidArguments;
    const policy: @import("0_commands/frontend_jobs.zig").Jobs = if (args.len == 4) try @import("0_commands/frontend_jobs.zig").Jobs.parse(args[3]) else .auto;
    const jobs = policy.resolve();
    std.debug.print("Frontend jobs: {d}\n", .{jobs});
    const dir = try std.fs.path.resolve(allocator, &.{args[1]});
    const files = try sf.collectModule(&allocator, init.io, "core", dir);
    const module: Module = .{ .directory = dir, .files = files.items, .jobs = jobs };
    if (report) |mode| return measureSafety(init.io, std.heap.smp_allocator, module, mode);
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
    const sample = try measure(init.io, module, &cold, null, 0);
    std.debug.print("Cold session: {d:.3} ms, {d} modules, {d:.2} MiB retained\n", .{
        milliseconds(sample.total, 1),                                cold.entries.items.len,
        @as(f64, @floatFromInt(cold.retained_bytes)) / (1024 * 1024),
    });
    std.debug.print("scenario,mode,frontend_ms,tokenizing_ms,syntaxing_ms,module_ms,global_ms,safety_ms,hits,misses,retained_MiB\n", .{});
    for ([_][]const u8{ "unchanged", "local_edit", "import_edit", "core_edit" }, [_]?usize{ null, local, imported, core }, 0..) |name, edit, index| {
        if (index != 0 and edit == null) continue;
        try benchmark(init.io, module, name, edit, iterations, false);
        try benchmark(init.io, module, name, edit, iterations, true);
    }
}
