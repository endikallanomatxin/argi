//! Real-core source tests. Each check owns a compilation region, like the CLI;
//! sources and immutable module snapshots have separate, explicitly checked owners.
const std = @import("std");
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
        return self.inspectModule(allocator, directory, expected, null);
    }

    fn inspectModule(self: *Environment, allocator: std.mem.Allocator, directory: []const u8, expected: ?ExpectedDiagnostic, check_graph: ?GraphCheck) !Stats {
        errdefer std.debug.print("real-core module case: {s}\n", .{directory});
        const root = try std.fs.path.resolve(allocator, &.{directory});
        defer allocator.free(root);
        var files = try sf.collectModuleWithOptions(&allocator, self.io, .{ .source_overrides = self.core.items }, root);
        defer sf.freeList(&allocator, &files);
        return self.run(allocator, files.items, root, expected, null, check_graph);
    }

    fn run(self: *Environment, a: std.mem.Allocator, files: []const sf.SourceFile, root: []const u8, expected_diagnostic: ?ExpectedDiagnostic, execution: ?Execution, check_graph: ?GraphCheck) !Stats {
        // Shared immutable facts intentionally borrow the compilation lifetime.
        // This is not an assertion that all inference scratch is freed individually.
        var invocation = std.heap.ArenaAllocator.init(a);
        defer invocation.deinit();
        const work = invocation.allocator();
        var diagnostics = try diag.Diagnostics.init(&work, files);
        defer diagnostics.deinit();
        var pipeline = frontend.FrontendPipeline.init(work, self.io, &diagnostics, .{
            .entry_module_dir = root,
            .module_cache = &self.cache,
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
        if (check_graph) |inspect| try inspect(graph orelse return error.MissingGraph);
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

test "safety projects local trust while preserving compiled procedure obligations" {
    const sg = @import("global/graph.zig");
    const inference = @import("safety/transformer_graph.zig");
    const decision = @import("safety/decision_transformer.zig");
    const a = std.testing.allocator;
    var environment = try Environment.init(a, std.testing.io);
    defer environment.deinit();
    const file = for (environment.core.items) |*candidate| {
        if (std.mem.endsWith(u8, candidate.path, "/heap_allocation/Allocator.rg")) break candidate;
    } else return error.MissingCoreAllocator;
    const original = file.code;
    const source = try std.mem.concat(a, u8, &.{
        original,
        \\
        \\proof_test_gate := (.first: &Allocation, .second: &Allocation, .pass: Bool, .span: UIntNative) -> () {
        \\    if span > second&._storage_address - first&._storage_address { abort }
        \\    if pass {
        \\        _require_disjoint_allocations(.first = first, .second = second)
        \\        _trust_disjoint_allocations(.first = first, .second = second)
        \\    } else {
        \\        abort
        \\    }
        \\}
        \\proof_test_forward := (.first: &Allocation, .second: &Allocation, .pass: Bool) -> () {
        \\    proof_test_gate(.first = second, .second = first, .pass = pass, .span = first&._storage_size / second&._storage_size)
        \\}
        \\proof_test_same_flag := (.left: Bool, .right: Bool) -> () {
        \\    if left != right { abort }
        \\}
        \\proof_test_flag_outcome := (.flag: Bool) -> (.result: (..accepted, ..skipped)) {
        \\    proof_test_same_flag(.left = flag, .right = true)
        \\    result = ..accepted
        \\}
        \\proof_test_forward_outcome := (.flag: Bool) -> (.result: (..accepted, ..skipped)) {
        \\    result = proof_test_flag_outcome(.flag = flag)
        \\}
        \\proof_test_clear := (.target: $&Bool) -> () {
        \\    target& = false
        \\}
        \\proof_test_snapshot := (.before: Bool, .target: $&Bool, .copy: Bool) -> (.result: (..accepted, ..skipped)) {
        \\    proof_test_clear(.target = target)
        \\    if before != copy { abort }
        \\    if before { result = ..accepted } else { result = ..skipped }
        \\}
        \\proof_test_snapshot_alias := (.initial: Bool) -> (.result: (..accepted, ..skipped)) {
        \\    flag :: Bool = initial
        \\    result = proof_test_snapshot(.before = flag, .target = $&flag, .copy = flag)
        \\    if flag { abort }
        \\}
        \\proof_test_number := (.target: $&Bool) -> (.other: UIntNative, .result: UIntNative) {
        \\    target& = false
        \\    other = 0
        \\    result = 1
        \\}
        \\proof_test_number_forward := (.target: $&Bool) -> (.other: UIntNative, .result: UIntNative) {
        \\    pair ::= proof_test_number(.target = target)
        \\    other = pair.other
        \\    result = pair.result
        \\}
        \\proof_test_call_condition := (.initial: Bool, .count: UIntNative) -> (.result: (..accepted, ..skipped)) {
        \\    flag :: Bool = initial
        \\    selected ::= proof_test_number_forward(.target = $&flag).result
        \\    if selected == count {
        \\        if flag { abort }
        \\        result = ..accepted
        \\    } else {
        \\        if flag { abort }
        \\        result = ..skipped
        \\    }
        \\}
        \\proof_test_count_outcome := (.count: UIntNative) -> (.result: (..accepted, ..skipped)) {
        \\    if count == 0 { result = ..skipped } else { result = ..accepted }
        \\}
        \\proof_test_forward_count := (.count: UIntNative) -> (.result: (..accepted, ..skipped)) {
        \\    result = proof_test_count_outcome(.count = count)
        \\}
        \\proof_test_flip := (.choice: (..accepted, ..skipped)) -> (.result: (..accepted, ..skipped)) {
        \\    match choice {
        \\        ..accepted { result = ..skipped }
        \\        ..skipped { result = ..accepted }
        \\    }
        \\}
        \\proof_test_flip_count := (.count: UIntNative) -> (.result: (..accepted, ..skipped)) {
        \\    choice := proof_test_count_outcome(.count = count).result
        \\    result = proof_test_flip(.choice = choice).result
        \\}
        \\proof_test_flip_literal := () -> (.result: (..accepted, ..skipped)) {
        \\    result = proof_test_flip(.choice = ..accepted).result
        \\}
        \\proof_test_write_tag := (.target: $&(..accepted, ..skipped)) -> () {
        \\    target& = ..skipped
        \\}
        \\proof_test_read_tag := (.target: $&(..accepted, ..skipped)) -> (.result: (..accepted, ..skipped)) {
        \\    result = target&
        \\}
        \\proof_test_forward_tag := () -> (.result: (..accepted, ..skipped)) {
        \\    tag :: (..accepted, ..skipped) = ..accepted
        \\    proof_test_write_tag(.target = $&tag)
        \\    result = proof_test_read_tag(.target = $&tag).result
        \\}
        \\proof_test_plain_error := (.flag: Bool) -> (.result: Errable#(Void, (..failed))) {
        \\    if flag { result = ..error(.reason = ..failed) } else { result = ..ok Void() }
        \\}
        \\proof_test_observed_outcome := (.allocation: &Allocation) -> (.result: (..accepted, ..skipped)) {
        \\    if allocation&._storage_size == 0 { abort }
        \\    result = ..accepted
        \\}
        \\proof_test_forward_observation := (.allocation: $&Allocation) -> (.result: (..accepted, ..skipped)) {
        \\    assume allocation
        \\    result = proof_test_observed_outcome()
        \\}
        \\proof_test_short_circuit := (.first: &Allocation, .second: &Allocation, .size: UIntNative) -> () {
        \\    if size != 0 and second&._storage_size == 0 { abort }
        \\    if size == 0 or first&._storage_size == 0 { abort }
        \\}
        \\ProofTestAuthorization := Errable#(AcquiredStorage, (..out_of_memory))
        \\proof_test_native_authorization := (.ffi: $&ForeignFunctionInterface) -> (.result: ProofTestAuthorization) {
        \\    assume ffi
        \\    address ::= _acquire_zeroed_c_heap(.alignment = 8, .size = 8, .ffi = ffi).address
        \\    if address == 0 { result = ..error(.reason = ..out_of_memory); return }
        \\    copy := address
        \\    _require_storage_capability(.address = copy)
        \\    result = ..ok(._address = copy, ._size = 8, ._alignment = 8)
        \\}
        \\proof_test_reuse_packed_address := (.ffi: $&ForeignFunctionInterface) -> (.result: ProofTestAuthorization) {
        \\    address ::= _acquire_zeroed_c_heap(.alignment = 8, .size = 8, .ffi = ffi).address
        \\    copy := address
        \\    result = ..ok(._address = address, ._size = 8, ._alignment = 8)
        \\    _require_storage_capability(.address = copy)
        \\}
        \\proof_test_publish_address_twice := (.ffi: $&ForeignFunctionInterface) -> (.result: ProofTestAuthorization) {
        \\    address ::= _acquire_zeroed_c_heap(.alignment = 8, .size = 8, .ffi = ffi).address
        \\    copy := address
        \\    first :: ProofTestAuthorization = ..ok(._address = address, ._size = 8, ._alignment = 8)
        \\    result = ..ok(._address = copy, ._size = 8, ._alignment = 8)
        \\}
        \\proof_test_consume_address := (.ffi: $&ForeignFunctionInterface, .root: &Allocation) -> () {
        \\    address ::= _acquire_zeroed_c_heap(.alignment = 8, .size = 8, .ffi = ffi).address
        \\    if address == 0 { return }
        \\    copy := address
        \\    trusted_establish_inherited_storage(.address = copy, .root = erase_reference#(Allocation)(.base = root).reference)
        \\}
        \\proof_test_acquisition_loop := (.ffi: $&ForeignFunctionInterface, .root: &Allocation, .count: UIntNative) -> () {
        \\    remaining :: UIntNative = count
        \\    while remaining != 0 {
        \\        remaining = remaining - 1
        \\        address ::= _acquire_zeroed_c_heap(.alignment = 8, .size = 8, .ffi = ffi).address
        \\        if address == 0 { continue }
        \\        copy := address
        \\        trusted_establish_inherited_storage(.address = copy, .root = erase_reference#(Allocation)(.base = root).reference)
        \\    }
        \\}
        \\proof_test_consume_receipt := (.receipt: AcquiredStorage, .root: &Any) -> (.result: AcquiredStorage) {
        \\    trusted_establish_inherited_storage(.address = receipt._address, .root = root)
        \\    result = ~receipt
        \\}
        \\proof_test_spend_receipt := (.ffi: $&ForeignFunctionInterface, .root: &Any) -> (.result: ProofTestAuthorization) {
        \\    acquired ::= proof_test_native_authorization(.ffi = ffi)
        \\    match acquired {
        \\        ..error _ { result = ..error(.reason = ..out_of_memory) }
        \\        ..ok ~receipt {
        \\            spent ::= proof_test_consume_receipt(.receipt = ~receipt, .root = root).result
        \\            result = ..ok ~spent
        \\        }
        \\    }
        \\}
        \\ProofTestHolder := (.ffi: $&ForeignFunctionInterface)
        \\proof_test_projected_authorization := (.holder: $&ProofTestHolder) -> (.result: ProofTestAuthorization) {
        \\    assume ffi := holder&.ffi
        \\    acquired ::= proof_test_native_authorization()
        \\    match acquired {
        \\        ..error _ { result = ..error(.reason = ..out_of_memory) }
        \\        ..ok ~receipt {
        \\            receipt._size = 4
        \\            _require_storage_capability(.address = receipt._address)
        \\            receipt._address = 0
        \\            result = ..ok ~receipt
        \\        }
        \\    }
        \\}
        \\proof_test_ffi_identity := (.ffi: $&ForeignFunctionInterface) -> (.result: $&ForeignFunctionInterface) {
        \\    result = ffi
        \\}
        \\proof_test_direct_projection := (.holder: $&ProofTestHolder) -> (.result: ProofTestAuthorization) {
        \\    ffi := proof_test_ffi_identity(.ffi = proof_test_holder_identity(.holder = holder).result&.ffi).result
        \\    result = proof_test_native_authorization(.ffi = ffi).result
        \\}
        \\proof_test_holder_identity := (.holder: $&ProofTestHolder) -> (.result: $&ProofTestHolder) {
        \\    result = holder
        \\}
        \\proof_test_forward_projection := (.holder: $&ProofTestHolder) -> (.result: ProofTestAuthorization) {
        \\    result = proof_test_direct_projection(.holder = proof_test_holder_identity(.holder = holder).result).result
        \\}
        \\proof_test_projected_snapshot := (.ffi: $&ForeignFunctionInterface) -> (.result: ProofTestAuthorization) {
        \\    acquired ::= proof_test_native_authorization(.ffi = ffi)
        \\    match acquired {
        \\        ..error _ { result = ..error(.reason = ..out_of_memory) }
        \\        ..ok ~receipt {
        \\            copy := receipt._address
        \\            _require_storage_capability(.address = copy)
        \\            result = ..ok ~receipt
        \\        }
        \\    }
        \\}
        \\proof_test_accept_deallocator := (.deallocator: Virtual#(Deallocator)) -> () {}
        \\proof_test_forward_deallocator := (.deallocator: Virtual#(Deallocator)) -> () {
        \\    proof_test_accept_deallocator(.deallocator = deallocator)
        \\}
        \\ProofTestDeallocator := (.marker: UInt8)
        \\implement Deinit#(ProofTestDeallocator) (
        \\    .deinit = (.self: $&ProofTestDeallocator) -> () {}
        \\)
        \\implement Deallocator#($&ProofTestDeallocator) (
        \\    ._deallocate = (.self: $&ProofTestDeallocator, .data: RawPointer#(UInt8), .size: UIntNative, .alignment: UIntNative) -> () {}
        \\)
        \\proof_test_owned_receiver := (.input: ProofTestDeallocator, .replacement: ProofTestDeallocator) -> (.result: ProofTestDeallocator) {
        \\    owner ::= ~input
        \\    owner.marker = 2
        \\    deallocator := Virtual#(Deallocator)($&owner)
        \\    proof_test_forward_deallocator(.deallocator = deallocator)
        \\    owner = ~replacement
        \\    result = ~owner
        \\}
        \\proof_test_capture := (.memory: $&Memory) -> () {
        \\    deallocator := Virtual#(Deallocator)(memory)
        \\    proof_test_forward_deallocator(.deallocator = deallocator)
        \\}
        \\proof_test_round := (.size: UIntNative, .alignment: UIntNative) -> (.result: UIntNative) {
        \\    rounded ::= page_allocator_round_up(.size = size, .alignment = alignment).rounded
        \\    result = rounded
        \\}
        \\proof_test_shared_flag := (.flag: Bool) -> () {
        \\    proof_test_same_flag(.left = flag, .right = flag)
        \\}
        \\proof_test_capacity := (.allocation: $&Allocation) -> () {
        \\    capacity :: UIntNative = allocation&._storage_size
        \\    capacity = capacity + 1
        \\    if capacity < allocation&._release_size { abort }
        \\}
        \\proof_test_write := (.value: $&Bool) -> () {
        \\    value&= true
        \\}
        \\proof_test_stop := () -> () { abort }
        \\proof_test_stopping_read := (.allocation: &Allocation) -> () {
        \\    if allocation&._storage_size == 0 { abort }
        \\    proof_test_stop()
        \\    flag :: Bool = false
        \\    proof_test_write(.value = $&flag)
        \\}
        \\proof_test_identity := (.allocation: $&Allocation) -> (.result: $&Allocation) {
        \\    result = allocation
        \\}
        \\ProofTestNumber := (.number: UIntNative)
        \\ProofTestEnvelope := (.inner: ProofTestNumber)
        \\proof_test_copy_number := (.value: ProofTestNumber) -> (.result: UIntNative) {
        \\    result = value.number
        \\}
        \\proof_test_forward_number := (.value: ProofTestNumber) -> (.result: UIntNative) {
        \\    result = proof_test_copy_number(.value = value).result
        \\}
        \\proof_test_optional_number := (.value: ProofTestNumber) -> (.result: ?UIntNative) {
        \\    result = ..some(.value = value.number)
        \\}
        \\proof_test_read_number := (.value: &ProofTestNumber) -> (.result: UIntNative) {
        \\    result = value&.number
        \\}
        \\proof_test_project_number := (.value: &ProofTestEnvelope) -> (.result: UIntNative) {
        \\    result = proof_test_read_number(.value = &value&.inner).result
        \\}
        \\proof_test_capacity_forward := (.allocation: $&Allocation) -> () {
        \\    proof_test_capacity(.allocation = proof_test_identity(.allocation = allocation).result)
        \\}
        \\proof_test_recursive_partner := (.allocation: &Allocation) -> () {
        \\    proof_test_recursive(.allocation = allocation, .descend = false)
        \\}
        \\proof_test_recursive := (.allocation: &Allocation, .descend: Bool) -> () {
        \\    if descend {
        \\        proof_test_recursive_partner(.allocation = allocation)
        \\    } else {
        \\        if allocation&._storage_size == 0 { abort }
        \\    }
        \\}
        \\proof_test_recursive_comparison := (.target: $&Bool, .descend: Bool) -> (.result: UIntNative) {
        \\    if descend {
        \\        if proof_test_recursive_comparison(.target = target, .descend = false).result == 0 {
        \\            result = 1
        \\        } else {
        \\            result = 2
        \\        }
        \\    } else {
        \\        target& = false
        \\        result = 0
        \\    }
        \\}
        \\proof_test_loop := (.allocation: &Allocation, .enabled: Bool) -> () {
        \\    pending :: Bool = enabled
        \\    second :: Bool = false
        \\    index :: UIntNative = 0
        \\    while pending {
        \\        index = index + 1
        \\        if index > 2 { abort }
        \\        if second {
        \\            _require_disjoint_allocations(.first = allocation, .second = allocation)
        \\            pending = false
        \\        }
        \\        second = true
        \\    }
        \\}
        \\proof_test_shared := (.allocation: &Allocation) -> () {
        \\    _require_disjoint_allocations(.first = allocation, .second = allocation)
        \\}
    });
    defer a.free(source);
    file.code = source;
    defer file.code = original;
    _ = try environment.check(.{
        .name = "separation_summary",
        .files = &.{.{ .path = "main.rg", .code =
        \\main := (.system: System) -> () {
        \\    allocator ::= GeneralPurposeAllocator(.allocator = system.page_allocator)
        \\    first ::= unwrap_or_abort(.value = allocate_bytes(.self = $&allocator, .size = 1, .alignment = 1))
        \\    second ::= unwrap_or_abort(.value = allocate_bytes(.self = $&allocator, .size = 1, .alignment = 1))
        \\    proof_test_forward(.first = &first, .second = &second, .pass = true)
        \\    if first.size == 0 { proof_test_shared(.allocation = &first) }
        \\    proof_test_shared_flag(.flag = first.size != 0)
        \\    proof_test_forward_observation(.allocation = $&first)
        \\    proof_test_short_circuit(.first = &first, .second = &second, .size = 1)
        \\    proof_test_publish_address_twice(.ffi = system.ffi)
        \\    proof_test_spend_receipt(.ffi = system.ffi, .root = erase_reference#(Allocation)(.base = &first).reference)
        \\    proof_test_acquisition_loop(.ffi = system.ffi, .root = &first, .count = 3)
        \\    proof_test_consume_address(.ffi = system.ffi, .root = &first)
        \\    proof_test_reuse_packed_address(.ffi = system.ffi)
        \\    proof_test_native_authorization(.ffi = system.ffi)
        \\    holder :: ProofTestHolder = (.ffi = system.ffi)
        \\    proof_test_projected_snapshot(.ffi = system.ffi)
        \\    proof_test_forward_projection(.holder = $&holder)
        \\    proof_test_projected_authorization(.holder = $&holder)
        \\    owned_deallocator :: ProofTestDeallocator = (.marker = 1)
        \\    replacement_deallocator :: ProofTestDeallocator = (.marker = 0)
        \\    proof_test_owned_receiver(.input = ~owned_deallocator, .replacement = ~replacement_deallocator)
        \\    proof_test_capture(.memory = system.memory)
        \\    proof_test_round(.size = first.size, .alignment = 1)
        \\    proof_test_snapshot_alias(.initial = first.size != 0)
        \\    proof_test_flip_literal()
        \\    proof_test_forward_tag()
        \\    proof_test_plain_error(.flag = first.size != 0)
        \\    proof_test_flip_count(.count = first.size)
        \\    proof_test_call_condition(.initial = first.size != 0, .count = first.size)
        \\    proof_test_forward_count(.count = first.size)
        \\    proof_test_forward_outcome(.flag = first.size != 0)
        \\    comparison_target :: Bool = true
        \\    proof_test_recursive_comparison(.target = $&comparison_target, .descend = true)
        \\    proof_test_loop(.allocation = &first, .enabled = first.size == 0)
        \\    proof_test_recursive(.allocation = &first, .descend = first.size != 0)
        \\    envelope :: ProofTestEnvelope = (.inner = (.number = 1))
        \\    proof_test_optional_number(.value = (.number = 1))
        \\    proof_test_forward_number(.value = (.number = 1))
        \\    proof_test_project_number(.value = &envelope)
        \\    proof_test_capacity_forward(.allocation = $&first)
        \\    if first.size == 0 { proof_test_stopping_read(.allocation = &first) }
        \\    flag :: Bool = false
        \\    proof_test_write(.value = $&flag)
        \\}
        }},
        .check_graph = struct {
            fn find(graph: *const sg.GlobalSemanticGraph, name: []const u8) !sg.GlobalFunctionId {
                for (graph.functions.items, 0..) |function, index| {
                    if (std.mem.eql(u8, graph.text(graph.declarationSourceName(function.declaration)), name))
                        return @enumFromInt(index);
                }
                return error.MissingProofTestFunction;
            }

            fn check(graph: *const sg.GlobalSemanticGraph) !void {
                var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
                defer storage.deinit();
                var context: decision.Context = .{ .allocator = std.testing.allocator };
                defer context.deinit();
                var summaries: inference.ProcedureSummaries = .{ .semantic = graph, .context = &context, .arena = storage.allocator() };
                defer summaries.deinit();
                const guard_id = try find(graph, "_require_disjoint_allocations");
                try std.testing.expect(graph.function(guard_id).safety_primitive == .none);
                const forward = (try summaries.infer(try find(graph, "proof_test_forward"))).?;
                const shared = (try summaries.infer(try find(graph, "proof_test_shared"))).?;
                const shared_relation = shared.effect;
                const shared_live = try context.variable(decision.Relation.coordinate(@enumFromInt(1), .input));
                try std.testing.expectEqual(try context.select(shared_live, .no, .yes), shared_relation.violates);
                // The runtime arithmetic is opaque here. The abstract
                // normal edge retains only the shared liveness requirement.
                try std.testing.expectEqual(shared_live, try shared_relation.returnDomain(&context));
                const outcome_id = try find(graph, "proof_test_flag_outcome");
                const outcome = (try summaries.infer(outcome_id)).?.effect;
                const allowed = try context.variable(decision.Relation.coordinate(@enumFromInt(0), .input));
                try std.testing.expectEqual(allowed, try outcome.returnDomain(&context));
                try std.testing.expectEqual(decision.Formula.no, outcome.violates);
                const forwarded_id = try find(graph, "proof_test_forward_outcome");
                const forwarded = (try summaries.infer(forwarded_id)).?.effect;
                try std.testing.expectEqual(allowed, try forwarded.returnDomain(&context));
                try std.testing.expect(try outcome.covers(forwarded, &context));
                try std.testing.expect(try forwarded.covers(outcome, &context));
                const snapshot = (try summaries.infer(try find(graph, "proof_test_snapshot_alias"))).?.effect;
                const tag = try context.variable(decision.Relation.coordinate(@enumFromInt(1), .input));
                try std.testing.expectEqual(decision.Formula.yes, try snapshot.returnDomain(&context));
                try std.testing.expectEqual(decision.Formula.no, snapshot.violates);
                try std.testing.expect(try snapshot.establishes(allowed, try context.select(tag, .no, .yes), &context));
                try std.testing.expect(try snapshot.establishes(try context.select(allowed, .no, .yes), tag, &context));
                const condition = (try summaries.infer(try find(graph, "proof_test_call_condition"))).?.effect;
                try std.testing.expectEqual(decision.Formula.yes, try condition.returnDomain(&context));
                try std.testing.expectEqual(decision.Formula.no, condition.violates);
                const count = (try summaries.infer(try find(graph, "proof_test_forward_count"))).?;
                try std.testing.expectEqualSlices(usize, &.{0}, count.untracked_scalar_arguments);
                try std.testing.expectEqual(decision.Formula.yes, try count.effect.returnDomain(&context));
                try std.testing.expectEqual(decision.Formula.no, count.effect.violates);
                try std.testing.expect(!try count.effect.referencesCell(@enumFromInt(0), &context, context.allocator));
                try std.testing.expect(!try count.effect.establishes(.yes, tag, &context));
                try std.testing.expect(!try count.effect.establishes(.yes, try context.select(tag, .no, .yes), &context));
                const flipped = (try summaries.infer(try find(graph, "proof_test_flip_count"))).?.effect;
                try std.testing.expect(try flipped.covers(count.effect, &context));
                try std.testing.expect(try count.effect.covers(flipped, &context));
                const flip = (try summaries.infer(try find(graph, "proof_test_flip"))).?.effect;
                try std.testing.expect(try flip.establishes(allowed, try context.select(tag, .no, .yes), &context));
                try std.testing.expect(try flip.establishes(try context.select(allowed, .no, .yes), tag, &context));
                const literal_flip = (try summaries.infer(try find(graph, "proof_test_flip_literal"))).?.effect;
                try std.testing.expectEqual(decision.Formula.yes, try literal_flip.returnDomain(&context));
                try std.testing.expect(try literal_flip.establishes(.yes, allowed, &context));
                const written_tag = (try summaries.infer(try find(graph, "proof_test_forward_tag"))).?.effect;
                try std.testing.expectEqual(decision.Formula.yes, try written_tag.returnDomain(&context));
                try std.testing.expectEqual(decision.Formula.no, written_tag.violates);
                try std.testing.expect(try written_tag.establishes(.yes, allowed, &context));
                const plain_error = (try summaries.infer(try find(graph, "proof_test_plain_error"))).?.effect;
                try std.testing.expectEqual(decision.Formula.yes, try plain_error.returnDomain(&context));
                try std.testing.expectEqual(decision.Formula.no, plain_error.violates);
                try std.testing.expect(try plain_error.establishes(allowed, tag, &context));
                try std.testing.expect(try plain_error.establishes(try context.select(allowed, .no, .yes), try context.select(tag, .no, .yes), &context));
                const observed_id = try find(graph, "proof_test_observed_outcome");
                const observed = (try summaries.infer(observed_id)).?.effect;
                const forwarded_observation_id = try find(graph, "proof_test_forward_observation");
                const forwarded_observation = (try summaries.infer(forwarded_observation_id)).?.effect;
                const live = try context.variable(decision.Relation.coordinate(@enumFromInt(1), .input));
                try std.testing.expectEqual(live, try forwarded_observation.returnDomain(&context));
                try std.testing.expectEqual(try context.select(live, .no, .yes), forwarded_observation.violates);
                try std.testing.expect(try observed.covers(forwarded_observation, &context));
                try std.testing.expect(try forwarded_observation.covers(observed, &context));
                const short_circuit = (try summaries.infer(try find(graph, "proof_test_short_circuit"))).?.effect;
                const short_first_live = try context.variable(decision.Relation.coordinate(@enumFromInt(3), .input));
                const short_second_live = try context.variable(decision.Relation.coordinate(@enumFromInt(4), .input));
                // The size comparisons are opaque. An unsafe evaluation
                // of a right operand can coexist with a normal path.
                try std.testing.expectEqual(short_first_live, try short_circuit.returnDomain(&context));
                const short_both_live = try context.select(short_first_live, short_second_live, .no);
                try std.testing.expectEqual(try context.select(short_both_live, .no, .yes), short_circuit.violates);
                const native = (try summaries.infer(try find(graph, "proof_test_native_authorization"))).?.effect;
                const ffi_live = try context.variable(decision.Relation.coordinate(@enumFromInt(1), .input));
                try std.testing.expectEqual(ffi_live, try native.returnDomain(&context));
                try std.testing.expectEqual(try context.select(ffi_live, .no, .yes), native.violates);
                const error_tag = try context.variable(decision.Relation.coordinate(@enumFromInt(2), .input));
                const occupied = try context.variable(decision.Relation.coordinate(@enumFromInt(4), .input));
                const origin = try context.variable(decision.Relation.coordinate(@enumFromInt(5), .input));
                const address_origin = try context.variable(decision.Relation.coordinate(@enumFromInt(6), .input));
                const size_origin = try context.variable(decision.Relation.coordinate(@enumFromInt(7), .input));
                const alignment_origin = try context.variable(decision.Relation.coordinate(@enumFromInt(8), .input));
                const success = try native.selectOutcome(try context.select(error_tag, .no, .yes), &context, storage.allocator());
                const failure = try native.selectOutcome(error_tag, &context, storage.allocator());
                try std.testing.expectEqual(ffi_live, try success.returnDomain(&context));
                try std.testing.expectEqual(ffi_live, try failure.returnDomain(&context));
                try std.testing.expect(try success.establishes(ffi_live, try context.select(occupied, origin, .no), &context));
                try std.testing.expect(try failure.establishes(ffi_live, try context.select(occupied, .no, try context.select(origin, .no, .yes)), &context));
                try std.testing.expect(try success.establishes(ffi_live, address_origin, &context));
                try std.testing.expect(try success.establishes(ffi_live, try context.select(size_origin, .no, .yes), &context));
                try std.testing.expect(try success.establishes(ffi_live, try context.select(alignment_origin, .no, .yes), &context));
                try std.testing.expect(try failure.establishes(ffi_live, try context.select(address_origin, .no, .yes), &context));
                const reused = (try summaries.infer(try find(graph, "proof_test_reuse_packed_address"))).?.effect;
                try std.testing.expectEqual(ffi_live, try reused.returnDomain(&context));
                try std.testing.expectEqual(try context.select(ffi_live, .no, .yes), reused.violates);
                const consumed = (try summaries.infer(try find(graph, "proof_test_consume_address"))).?.effect;
                const consume_ffi_live = try context.variable(decision.Relation.coordinate(@enumFromInt(2), .input));
                const consume_root_live = try context.variable(decision.Relation.coordinate(@enumFromInt(3), .input));
                try std.testing.expectEqual(consume_ffi_live, try consumed.returnDomain(&context));
                const consume_inputs_live = try context.select(consume_ffi_live, consume_root_live, .no);
                try std.testing.expectEqual(try context.select(consume_inputs_live, .no, .yes), consumed.violates);
                const acquisition_loop = (try summaries.infer(try find(graph, "proof_test_acquisition_loop"))).?.effect;
                const loop_ffi = try context.variable(decision.Relation.coordinate(@enumFromInt(3), .input));
                const loop_root = try context.variable(decision.Relation.coordinate(@enumFromInt(4), .input));
                const loop_safe = try context.select(loop_ffi, loop_root, .no);
                try std.testing.expectEqual(decision.Formula.yes, try acquisition_loop.returnDomain(&context));
                try std.testing.expectEqual(try context.select(loop_safe, .no, .yes), acquisition_loop.violates);
                const spent = (try summaries.infer(try find(graph, "proof_test_spend_receipt"))).?.effect;
                const spent_error_tag = try context.variable(decision.Relation.coordinate(@enumFromInt(4), .input));
                const spent_success = try spent.selectOutcome(try context.select(spent_error_tag, .no, .yes), &context, storage.allocator());
                const spent_address = try context.variable(decision.Relation.coordinate(@enumFromInt(8), .input));
                try std.testing.expectEqual(consume_inputs_live, try spent_success.returnDomain(&context));
                try std.testing.expect(try spent_success.establishes(consume_inputs_live, try context.select(spent_address, .no, .yes), &context));
                const repeated_publication = (try summaries.infer(try find(graph, "proof_test_publish_address_twice"))).?.effect;
                try std.testing.expectEqual(decision.Formula.no, try repeated_publication.returnDomain(&context));
                try std.testing.expectEqual(decision.Formula.yes, repeated_publication.violates);
                try std.testing.expectError(error.UnrepresentedStorageCapability, summaries.infer(try find(graph, "proof_test_projected_snapshot")));
                const projected = (try summaries.infer(try find(graph, "proof_test_projected_authorization"))).?.effect;
                const holder_live = ffi_live;
                const stored_ffi_live = try context.variable(decision.Relation.coordinate(@enumFromInt(2), .input));
                const both_observations = try context.select(holder_live, stored_ffi_live, .no);
                try std.testing.expectEqual(both_observations, try projected.returnDomain(&context));
                try std.testing.expectEqual(try context.select(both_observations, .no, .yes), projected.violates);
                const direct = (try summaries.infer(try find(graph, "proof_test_direct_projection"))).?.effect;
                try std.testing.expectEqual(both_observations, try direct.returnDomain(&context));
                try std.testing.expectEqual(try context.select(both_observations, .no, .yes), direct.violates);
                const forwarded_projection = (try summaries.infer(try find(graph, "proof_test_forward_projection"))).?.effect;
                try std.testing.expect(try direct.covers(forwarded_projection, &context));
                try std.testing.expect(try forwarded_projection.covers(direct, &context));
                const forward_deallocator = (try summaries.infer(try find(graph, "proof_test_forward_deallocator"))).?.effect;
                try std.testing.expectEqual(ffi_live, try forward_deallocator.returnDomain(&context));
                try std.testing.expectEqual(try context.select(ffi_live, .no, .yes), forward_deallocator.violates);
                const projected_error = try context.variable(decision.Relation.coordinate(@enumFromInt(3), .input));
                const projected_success = try projected.selectOutcome(try context.select(projected_error, .no, .yes), &context, storage.allocator());
                const overwritten_origin = try context.variable(decision.Relation.coordinate(@enumFromInt(7), .input));
                try std.testing.expectEqual(both_observations, try projected_success.returnDomain(&context));
                try std.testing.expect(try projected_success.establishes(both_observations, try context.select(overwritten_origin, .no, .yes), &context));
                const owned_summary = (try summaries.infer(try find(graph, "proof_test_owned_receiver"))).?;
                try std.testing.expectEqual(@as(usize, 1), owned_summary.result_origin_count);
                const owned_receiver = owned_summary.effect;
                const owned_input = try context.variable(decision.Relation.coordinate(@enumFromInt(0), .input));
                const replacement_input = try context.variable(decision.Relation.coordinate(@enumFromInt(1), .input));
                const both_owners = try context.select(owned_input, replacement_input, .no);
                try std.testing.expectEqual(both_owners, try owned_receiver.returnDomain(&context));
                try std.testing.expectEqual(try context.select(both_owners, .no, .yes), owned_receiver.violates);
                // Reorder only the already lowered call. The reference
                // checker admits the original program, where use precedes
                // the move. The experimental interpreter must reject a
                // use after a replacement occupies the same storage.
                const owned_id = try find(graph, "proof_test_owned_receiver");
                const owned_body = graph.blocks.items[@intFromEnum(graph.function(owned_id).body.?)];
                var reordered = graph.*;
                reordered.node_refs.items = try storage.allocator().dupe(sg.GlobalNodeId, graph.node_refs.items);
                const statements = reordered.node_refs.items[owned_body.nodes.start..][0..owned_body.nodes.len];
                const forwarding_id = try find(graph, "proof_test_forward_deallocator");
                const call_index = for (statements, 0..) |statement, ordinal| {
                    const content = graph.node(statement).content;
                    if (content == .function_call and content.function_call.callee == forwarding_id) break ordinal;
                } else return error.MissingCallTransformer;
                const restore_index = for (statements[call_index + 1 ..], call_index + 1..) |statement, ordinal| {
                    const content = graph.node(statement).content;
                    if (content == .assignment or content == .replacement) break ordinal;
                } else return error.MissingOwnerRestoration;
                const use = statements[call_index];
                std.mem.copyForwards(sg.GlobalNodeId, statements[call_index..restore_index], statements[call_index + 1 .. restore_index + 1]);
                statements[restore_index] = use;
                var stale_summaries: inference.ProcedureSummaries = .{ .semantic = &reordered, .context = &context, .arena = storage.allocator() };
                defer stale_summaries.deinit();
                const stale = (try stale_summaries.infer(owned_id)).?.effect;
                try std.testing.expectEqual(decision.Formula.no, try stale.returnDomain(&context));
                try std.testing.expectEqual(decision.Formula.yes, stale.violates);
                const capture = (try summaries.infer(try find(graph, "proof_test_capture"))).?.effect;
                try std.testing.expectEqual(ffi_live, try capture.returnDomain(&context));
                try std.testing.expectEqual(try context.select(ffi_live, .no, .yes), capture.violates);
                const round = (try summaries.infer(try find(graph, "page_allocator_round_up"))).?.effect;
                const round_wrapper = (try summaries.infer(try find(graph, "proof_test_round"))).?.effect;
                try std.testing.expectEqual(decision.Formula.yes, try round_wrapper.returnDomain(&context));
                const initialized = try context.variable(decision.Relation.coordinate(@enumFromInt(2), .input));
                try std.testing.expect(try round_wrapper.establishes(.yes, initialized, &context));
                try std.testing.expect(!try round_wrapper.readsEntry(@enumFromInt(2), &context, std.testing.allocator));
                try std.testing.expect(try round.covers(round_wrapper, &context));
                try std.testing.expect(try round_wrapper.covers(round, &context));
                const recursive_comparison = (try summaries.infer(try find(graph, "proof_test_recursive_comparison"))).?.effect;
                try std.testing.expectEqual(decision.Formula.yes, try recursive_comparison.returnDomain(&context));
                try std.testing.expectEqual(decision.Formula.no, recursive_comparison.violates);
                try std.testing.expect(try recursive_comparison.establishes(.yes, try context.select(allowed, .no, .yes), &context));
                const shared_flag = (try summaries.infer(try find(graph, "proof_test_shared_flag"))).?;
                try std.testing.expectEqual(decision.Formula.yes, try shared_flag.effect.returnDomain(&context));
                try std.testing.expectEqual(decision.Formula.no, shared_flag.effect.violates);
                const recursive = (try summaries.infer(try find(graph, "proof_test_recursive"))).?.effect;
                const partner_id = try find(graph, "proof_test_recursive_partner");
                try std.testing.expect(summaries.entries.contains(partner_id));
                const partner = (try summaries.infer(partner_id)).?.effect;
                const partner_live = try context.variable(decision.Relation.coordinate(@enumFromInt(1), .input));
                try std.testing.expectEqual(partner_live, try partner.returnDomain(&context));
                const recursive_live = try context.variable(decision.Relation.coordinate(@enumFromInt(2), .input));
                try std.testing.expectEqual(recursive_live, try recursive.returnDomain(&context));
                try std.testing.expectEqual(try context.select(recursive_live, .no, .yes), recursive.violates);
                const loop = (try summaries.infer(try find(graph, "proof_test_loop"))).?;
                const enabled = try context.variable(decision.Relation.coordinate(@enumFromInt(1), .input));
                const loop_live = try context.variable(decision.Relation.coordinate(@enumFromInt(2), .input));
                const safe = try context.select(enabled, loop_live, .yes);
                try std.testing.expectEqual(safe, try loop.effect.returnDomain(&context));
                try std.testing.expectEqual(try context.select(safe, .no, .yes), loop.effect.violates);
                const write = (try summaries.infer(try find(graph, "proof_test_write"))).?.effect;
                try std.testing.expectEqual(decision.Formula.yes, try write.returnDomain(&context));
                try std.testing.expect(try write.establishes(.yes, allowed, &context));
                const stopping = (try summaries.infer(try find(graph, "proof_test_stopping_read"))).?.effect;
                const stopping_live = try context.variable(decision.Relation.coordinate(@enumFromInt(1), .input));
                try std.testing.expectEqual(decision.Formula.no, try stopping.returnDomain(&context));
                try std.testing.expectEqual(try context.select(stopping_live, .no, .yes), stopping.violates);
                const optional_number = (try summaries.infer(try find(graph, "proof_test_optional_number"))).?.effect;
                try std.testing.expectEqual(decision.Formula.yes, try optional_number.returnDomain(&context));
                try std.testing.expectEqual(decision.Formula.no, optional_number.violates);
                const forwarded_number = (try summaries.infer(try find(graph, "proof_test_forward_number"))).?.effect;
                try std.testing.expectEqual(decision.Formula.yes, try forwarded_number.returnDomain(&context));
                try std.testing.expectEqual(decision.Formula.no, forwarded_number.violates);
                const projected_number = (try summaries.infer(try find(graph, "proof_test_project_number"))).?.effect;
                const envelope_live = try context.variable(decision.Relation.coordinate(@enumFromInt(1), .input));
                const field_live = try context.variable(decision.Relation.coordinate(@enumFromInt(2), .input));
                const field_initialized = try context.variable(decision.Relation.coordinate(@enumFromInt(3), .input));
                const field_ready = try context.select(envelope_live, try context.select(field_live, field_initialized, .no), .no);
                try std.testing.expectEqual(field_ready, try projected_number.returnDomain(&context));
                try std.testing.expectEqual(try context.select(field_ready, .no, .yes), projected_number.violates);
                const capacity_forward = (try summaries.infer(try find(graph, "proof_test_capacity_forward"))).?;
                const capacity_live = try context.variable(decision.Relation.coordinate(@enumFromInt(1), .input));
                try std.testing.expectEqual(capacity_live, try capacity_forward.effect.returnDomain(&context));
                try std.testing.expectEqual(try context.select(capacity_live, .no, .yes), capacity_forward.effect.violates);
                const relation = forward.effect;
                const pass = try context.variable(decision.Relation.coordinate(@enumFromInt(2), .input));
                const first_live = try context.variable(decision.Relation.coordinate(@enumFromInt(3), .input));
                const second_live = try context.variable(decision.Relation.coordinate(@enumFromInt(4), .input));
                const both_live = try context.select(first_live, second_live, .no);
                // Even when the Boolean gate aborts, an earlier metadata
                // read still requires both references to be live.
                try std.testing.expectEqual(try context.select(both_live, .no, .yes), relation.violates);
                const returned = try relation.returnDomain(&context);
                try std.testing.expect(returned != .no);
                try std.testing.expectEqual(returned, try context.select(pass, returned, .no));
                const local_fact = try context.variable(decision.Relation.coordinate(@enumFromInt(5), .input));
                try std.testing.expect(!try relation.establishes(returned, local_fact, &context));
            }
        }.check,
    });
}

test "safety composes custody through calls with and without results" {
    const sg = @import("global/graph.zig");
    const inference = @import("safety/transformer_graph.zig");
    const decision = @import("safety/decision_transformer.zig");
    const a = std.testing.allocator;
    var environment = try Environment.init(a, std.testing.io);
    defer environment.deinit();

    _ = try environment.check(.{
        .name = "owner_result",
        .files = &.{.{ .path = "main.rg", .code =
        \\Outcome := (..ok Allocation, ..failed)
        \\Token := (.flag: Bool)
        \\implement Deinit#(Token) (
        \\    .deinit = (.self: $&Token) -> () {}
        \\)
        \\consume_token := (.token: Token) -> () {
        \\    local ::= ~token
        \\    deinit(.self = $&local)
        \\}
        \\forward_token := (.token: Token) -> () {
        \\    consume_token(.token = ~token)
        \\}
        \\pack := (.owner: Allocation) -> (.result: Outcome) {
        \\    result = ..ok ~owner
        \\}
        \\forward_owner := (.owner: Allocation) -> (.result: Allocation) {
        \\    if owner.size == 0 { result = ~owner; return }
        \\    result = ~owner
        \\}
        \\forward := (.owner: Allocation) -> (.result: Outcome) {
        \\    local ::= forward_owner(.owner = ~owner).result
        \\    result = pack(.owner = ~local).result
        \\}
        \\repack := (.owner: Allocation) -> (.result: Outcome) {
        \\    intermediate ::= forward(.owner = ~owner).result
        \\    match intermediate {
        \\        ..ok ~payload {
        \\            local ::= ~payload
        \\            result = ..ok ~local
        \\        }
        \\        ..failed { result = ..failed }
        \\    }
        \\}
        \\main := (.system: System) -> () {
        \\    allocator ::= GeneralPurposeAllocator(.allocator = system.page_allocator)
        \\    owner ::= unwrap_or_abort(.value = allocate_bytes(.self = $&allocator, .size = 1))
        \\    token ::= Token(.flag = true)
        \\    forward_token(.token = ~token)
        \\    output ::= repack(.owner = ~owner)
        \\}
        }},
        .check_graph = struct {
            fn check(graph: *const sg.GlobalSemanticGraph) !void {
                var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
                defer storage.deinit();
                var context: decision.Context = .{ .allocator = std.testing.allocator };
                defer context.deinit();
                var summaries: inference.ProcedureSummaries = .{ .semantic = graph, .context = &context, .arena = storage.allocator() };
                defer summaries.deinit();
                var pack_id: ?sg.GlobalFunctionId = null;
                var repack_id: ?sg.GlobalFunctionId = null;
                var token_id: ?sg.GlobalFunctionId = null;
                for (graph.functions.items, 0..) |function, index| {
                    const name = graph.text(graph.declarationSourceName(function.declaration));
                    if (std.mem.eql(u8, name, "pack")) pack_id = @enumFromInt(index);
                    if (std.mem.eql(u8, name, "repack")) repack_id = @enumFromInt(index);
                    if (std.mem.eql(u8, name, "forward_token")) token_id = @enumFromInt(index);
                }
                const summary = (try summaries.infer(repack_id orelse return error.MissingProofTestFunction)) orelse
                    return error.MissingCallTransformer;
                const pack = (try summaries.infer(pack_id orelse return error.MissingProofTestFunction)) orelse
                    return error.MissingCallTransformer;
                const token = (try summaries.infer(token_id orelse return error.MissingProofTestFunction)).?;
                try std.testing.expectEqualSlices(usize, &.{0}, token.owning_arguments);
                const token_entry = try context.variable(decision.Relation.coordinate(@enumFromInt(0), .input));
                try std.testing.expectEqual(token_entry, try token.effect.returnDomain(&context));
                try std.testing.expectEqual(try context.select(token_entry, .no, .yes), token.effect.violates);
                try std.testing.expect(try token.effect.establishes(token_entry, try context.select(token_entry, .no, .yes), &context));
                const effect = summary.effect;
                const packed_effect = pack.effect;
                try std.testing.expect(try effect.covers(packed_effect, &context));
                try std.testing.expect(try packed_effect.covers(effect, &context));

                // Compose the exit test in entry coordinates. The input
                // owner is consumed and the selected payload takes custody.
                const occupied = try context.variable(decision.Relation.coordinate(@enumFromInt(0), .input));
                const result_occupied = try context.variable(decision.Relation.coordinate(@enumFromInt(3), .input));
                const vacant = try context.select(occupied, .no, .yes);
                try std.testing.expectEqual(occupied, try effect.returnDomain(&context));
                try std.testing.expectEqual(vacant, effect.violates);
                try std.testing.expect(try effect.establishes(occupied, try context.select(result_occupied, vacant, .no), &context));
            }
        }.check,
    });
}

test "safety relocation consumes local trust and publishes custody" {
    const sg = @import("global/graph.zig");
    const inference = @import("safety/transformer_graph.zig");
    const decision = @import("safety/decision_transformer.zig");
    const a = std.testing.allocator;
    var environment = try Environment.init(a, std.testing.io);
    defer environment.deinit();

    // Exercise the cross-reservation path of the real helper. The installed
    // helper also supports distinct slots within a single reservation.
    const file = for (environment.core.items) |*candidate| {
        if (std.mem.endsWith(u8, candidate.path, "/memory/MaybeUninit.rg")) break candidate;
    } else return error.MissingMaybeUninit;
    const original = file.code;
    const start = std.mem.lastIndexOf(u8, original, "    size ::= size_of(.type = t)") orelse return error.MissingRelocationGuard;
    const end = std.mem.indexOfPos(u8, original, start, "    trusted_opaque_relocate(") orelse return error.MissingRelocation;
    const source = try std.mem.concat(a, u8, &.{
        original[0..start],
        \\    _require_disjoint_allocations(.first = source_allocation, .second = destination_allocation)
        \\    _trust_disjoint_allocations(.first = source_allocation, .second = destination_allocation)
        \\
        ,
        original[end..],
    });
    defer a.free(source);
    file.code = source;
    defer file.code = original;

    _ = try environment.inspectModule(a, "tests/feature_tests/collections/28_dynamic_array_owning_growth", null, struct {
        fn check(graph: *const sg.GlobalSemanticGraph) !void {
            var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer storage.deinit();
            const arena = storage.allocator();
            var context: decision.Context = .{ .allocator = std.testing.allocator };
            defer context.deinit();

            const guard_id: sg.GlobalFunctionId = for (graph.functions.items, 0..) |function, index| {
                if (std.mem.eql(u8, graph.text(graph.declarationSourceName(function.declaration)), "_require_disjoint_allocations"))
                    break @enumFromInt(index);
            } else return error.MissingRelocationGuard;
            var summaries: inference.ProcedureSummaries = .{ .semantic = graph, .context = &context, .arena = arena };
            defer summaries.deinit();
            for (graph.functions.items) |function| {
                if (!std.mem.eql(u8, graph.text(graph.declarationSourceName(function.declaration)), "_trusted_uninit_relocate")) continue;
                const body = function.body orelse continue;
                const block = graph.blocks.items[@intFromEnum(body)];
                const statements = graph.node_refs.items[block.nodes.start..][0..block.nodes.len];
                for (statements, 0..) |statement, ordinal| {
                    const node = graph.node(statement).content;
                    if (node != .function_call or graph.function(node.function_call.callee).safety_primitive != .trusted_opaque_relocate) continue;
                    const fields = graph.node(node.function_call.input).content.struct_value_literal.fields;
                    const operands = graph.value_fields.items[fields.start..][0..2];
                    var bindings: [2]sg.GlobalBindingId = undefined;
                    var backings: [2]inference.Evidence.ObservedBacking = undefined;
                    for (operands, &bindings, &backings, 0..) |operand, *binding, *backing, index| {
                        const acquisition = inference.slotAcquisition(graph, body, statement, operand.value) orelse return error.MissingSlotEvidence;
                        binding.* = graph.node(acquisition.allocation).content.binding_use;
                        backing.* = .{ .binding = binding.*, .live = @enumFromInt(index + 2) };
                    }
                    const evidence: inference.Evidence = .{
                        .extra_slots = 9,
                        .procedure_summaries = &summaries,
                        .observed_backings = &backings,
                        .value_observations = &.{
                            .{ .storage = @enumFromInt(4), .live = @enumFromInt(8) },
                            .{ .storage = @enumFromInt(9), .live = @enumFromInt(10) },
                        },
                        .relocations = &.{.{
                            .statement = statement,
                            .source = @enumFromInt(4),
                            .destination = @enumFromInt(5),
                            .authority = @enumFromInt(6),
                            .relocatable = @enumFromInt(7),
                        }},
                    };
                    if (ordinal < 2) return error.MissingRelocationGuard;
                    const resolved = (try inference.inferStatementSequence(graph, body, statements[ordinal - 2 .. ordinal + 1], &bindings, &.{}, evidence, &context, arena)).?;
                    try std.testing.expect(summaries.entries.contains(guard_id));
                    try std.testing.expectEqual(@as(usize, 0), resolved.reservation_checks.len);
                    try std.testing.expectEqual(@as(usize, 11), resolved.width);
                    const effect = resolved.effect;
                    const ready = try effect.returnDomain(&context);
                    try std.testing.expect(ready != .no);
                    const owned = try context.variable(decision.Relation.coordinate(@enumFromInt(4), .input));
                    const destination_owned = try context.variable(decision.Relation.coordinate(@enumFromInt(5), .input));
                    const moved = try context.select(owned, .no, destination_owned);
                    try std.testing.expect(try effect.establishes(ready, moved, &context));
                    const old_view = try context.variable(decision.Relation.coordinate(@enumFromInt(8), .input));
                    const admitted_view = try context.select(old_view, ready, .no);
                    try std.testing.expect(admitted_view != .no);
                    const backing_live = try context.variable(decision.Relation.coordinate(@enumFromInt(2), .input));
                    const retired_view = try context.select(old_view, .no, backing_live);
                    try std.testing.expect(try effect.establishes(admitted_view, retired_view, &context));
                    const unrelated = try context.variable(decision.Relation.coordinate(@enumFromInt(10), .input));
                    const admitted_unrelated = try context.select(admitted_view, unrelated, .no);
                    try std.testing.expect(admitted_unrelated != .no);
                    try std.testing.expect(try effect.establishes(admitted_unrelated, unrelated, &context));
                    try std.testing.expectError(error.UnprovedSeparation, inference.inferCallEffect(graph, body, statement, &bindings, &.{}, evidence, &context, arena));

                    // Isolate the relocation from the guard's own metadata reads.
                    // Slot authority and separation cannot authorize traversing
                    // a reservation whose receipt has no read permission.
                    var bounded = evidence;
                    bounded.extra_slots = 11;
                    bounded.authority = &.{.{ .binding = bindings[0], .read = @enumFromInt(12) }};
                    var relocation = evidence.relocations[0];
                    relocation.separation = .{ .obligation = @enumFromInt(11) };
                    bounded.relocations = &.{relocation};
                    const bounded_effect = (try inference.inferCallEffect(graph, body, statement, &bindings, &.{}, bounded, &context, arena)).?.effect;
                    const separated = try context.variable(decision.Relation.coordinate(@enumFromInt(11), .input));
                    const readable = try context.variable(decision.Relation.coordinate(@enumFromInt(12), .input));
                    const bounded_ready = try context.select(separated, try context.select(readable, ready, .no), .no);
                    try std.testing.expectEqual(bounded_ready, try bounded_effect.returnDomain(&context));
                    try std.testing.expectEqual(try context.select(bounded_ready, .no, .yes), bounded_effect.violates);

                    return;
                }
            }
            return error.MissingRelocation;
        }
    }.check);
}

test "safety infers page acquisition outcomes from the installed provider" {
    const sg = @import("global/graph.zig");
    const inference = @import("safety/transformer_graph.zig");
    const decision = @import("safety/decision_transformer.zig");
    const allocator = std.testing.allocator;
    var environment = try Environment.init(allocator, std.testing.io);
    defer environment.deinit();

    _ = try environment.inspectModule(allocator, "tests/feature_tests/system/129_page_allocator_provider_access", null, struct {
        fn check(graph: *const sg.GlobalSemanticGraph) !void {
            var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer storage.deinit();
            const arena = storage.allocator();
            var context: decision.Context = .{ .allocator = std.testing.allocator };
            defer context.deinit();
            var summaries: inference.ProcedureSummaries = .{ .semantic = graph, .context = &context, .arena = arena };
            defer summaries.deinit();

            var checked: usize = 0;
            for (graph.functions.items, 0..) |function, index| {
                const name = graph.text(graph.declarationSourceName(function.declaration));
                if (!std.mem.eql(u8, name, "_memory_map_aligned") and
                    !std.mem.eql(u8, name, "_memory_acquire_storage")) continue;
                const id: sg.GlobalFunctionId = @enumFromInt(index);
                const summary = (try summaries.infer(id)) orelse return error.MissingCallTransformer;
                const effect = summary.effect;
                const tag = summary.formal_count.? + summary.observations.len;
                const range = @import("global/types.zig").variants(graph, summary.result_type.?).?;
                const tag_value = try context.variable(decision.Relation.coordinate(@enumFromInt(tag), .input));
                const inverted_tag = try context.select(tag_value, .no, .yes);
                const owner_is_second = @intFromEnum(summary.result_storage.owning_choice) != range.start;
                const success = try effect.selectOutcome(if (owner_is_second) tag_value else inverted_tag, &context, arena);
                const failure = try effect.selectOutcome(if (owner_is_second) inverted_tag else tag_value, &context, arena);
                const occupied = try context.variable(decision.Relation.coordinate(@enumFromInt(tag + 2), .input));
                const origin = try context.variable(decision.Relation.coordinate(@enumFromInt(tag + 3), .input));
                const safe = try context.select(effect.violates, .no, .yes);
                try std.testing.expect(try context.select(safe, try success.returnDomain(&context), .no) != .no);
                try std.testing.expect(try context.select(safe, try failure.returnDomain(&context), .no) != .no);
                try std.testing.expect(try success.establishes(safe, occupied, &context));
                try std.testing.expect(try success.establishes(safe, origin, &context));
                try std.testing.expect(try failure.establishes(safe, try context.select(occupied, .no, .yes), &context));
                try std.testing.expect(try failure.establishes(safe, try context.select(origin, .no, .yes), &context));
                checked += 1;
            }
            try std.testing.expectEqual(@as(usize, 2), checked);
        }
    }.check);
}

test "safety preserves argument reads at registered range checks" {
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
        \\    _require_disjoint_byte_ranges(.first = address&, .first_size = 1, .second = 2, .second_size = 1)
        \\}
        \\
        \\effect_test_allocation_trust := (.first: &Allocation, .second: &Allocation) -> () {
        \\    _trust_disjoint_allocations(.first = first, .second = second)
        \\}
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
        .name = "registered_range_guard_effect",
        .files = &.{.{ .path = "main.rg", .code =
        \\main := () -> () {
        \\    address: UIntNative = 0
        \\    effect_test_range_guard(&address)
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
        \\            second ::= allocate_bytes(.self = $&allocator, .size = 8, .alignment = 8)
        \\            match second {
        \\                ..error _ { abort }
        \\                ..ok ~right { effect_test_allocation_trust(&left, &right) }
        \\            }
        \\        }
        \\    }
        \\}
        }},
        .check_graph = struct {
            fn check(graph: *const @import("global/graph.zig").GlobalSemanticGraph) !void {
                const Reduced = @import("safety/relocation_effects.zig").ReducedRelocations;
                const Effect = @import("safety/effect_summary.zig").EffectSummary;
                const id = for (graph.functions.items, 0..) |function, index| {
                    if (function.body != null and std.mem.eql(u8, graph.text(graph.declarationSourceName(function.declaration)), "effect_test_range_guard"))
                        break @as(@import("global/graph.zig").GlobalFunctionId, @enumFromInt(index));
                } else return error.MissingEffectFunction;
                var publisher = Reduced.Publisher.init(std.testing.allocator, graph);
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
                    .failure => |diagnostic| try std.testing.expectEqual(Reduced.DiagnosticSite.read_backing_step, publication.diagnostic_sites[@intFromEnum(diagnostic)].step),
                    else => return error.AcceptedExpiredArgument,
                }
                const trusted = for (graph.functions.items, 0..) |function, index| {
                    if (function.body != null and std.mem.eql(u8, graph.text(graph.declarationSourceName(function.declaration)), "effect_test_allocation_trust"))
                        break @as(@import("global/graph.zig").GlobalFunctionId, @enumFromInt(index));
                } else return error.MissingEffectFunction;
                const trust = try publisher.inferFlow(trusted);
                try std.testing.expectEqual(@as(usize, 1), trust.effects.effects.items.len);
                const trust_effect = &trust.effects.effects.items[0];
                try std.testing.expectEqual(@as(usize, 4), trust_effect.checks.items.len);
                for (trust_effect.checks.items) |check_effect| {
                    switch (trust.diagnostic_sites[@intFromEnum(check_effect.origin.?)].step) {
                        Reduced.DiagnosticSite.read_backing_step, Reduced.DiagnosticSite.read_generation_step => {},
                        else => return error.UnexpectedDiagnostic,
                    }
                }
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
                        .failure => |diagnostic| try std.testing.expectEqual(Reduced.DiagnosticSite.read_backing_step, discarded.diagnostic_sites[@intFromEnum(diagnostic)].step),
                        else => return error.AcceptedExpiredArgument,
                    }
                }
            }
        }.check,
    });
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
        \\    result = ..ok(._address = address, ._size = 8, ._alignment = 8)
        \\}
        \\test_unpack_acquisition := (.ffi: $&ForeignFunctionInterface) -> () {
        \\    acquired ::= test_pack_acquisition(.ffi = ffi)
        \\    match acquired {
        \\        ..error _ { return }
        \\        ..ok ~owner {
        \\            moved ::= ~owner
        \\            _require_storage_capability(.address = moved._address)
        \\            abort
        \\        }
        \\    }
        \\}
        \\test_reuse_transferred_receipt := (.ffi: $&ForeignFunctionInterface) -> () {
        \\    address ::= _acquire_zeroed_c_heap(.alignment = 8, .size = 8, .ffi = ffi).address
        \\    if address == 0 { return }
        \\    owner: AcquiredStorage = (._address = address, ._size = 8, ._alignment = 8)
        \\    _require_storage_capability(.address = owner._address)
        \\    _require_storage_capability(.address = address) -- The receipt was moved into owner.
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
        .diagnostic = .{ .origin = .bundled_core, .message = "cannot bind one storage acquisition receipt to multiple linear inputs" },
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
        .name = "overwrite_live_receipt",
        .files = &.{.{ .path = "main.rg", .code =
        \\main := () -> () {
        \\    ffi ::= ForeignFunctionInterface()
        \\    test_overwrite_receipt(.ffi = $&ffi)
        \\}
        }},
        .diagnostic = .{ .origin = .bundled_core, .message = "cannot overwrite an outstanding storage acquisition receipt" },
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

test "safety publishes checked slot range and address effects" {
    const a = std.testing.allocator;
    var environment = try Environment.init(a, std.testing.io);
    defer environment.deinit();
    _ = try environment.inspectModule(a, "tests/feature_tests/execution/168_acquired_logical_slot", null, struct {
        fn check(graph: *const @import("global/graph.zig").GlobalSemanticGraph) !void {
            var publisher = @import("safety/relocation_effects.zig").ReducedRelocations.Publisher.init(std.testing.allocator, graph);
            defer publisher.deinit();
            const id = for (graph.functions.items, 0..) |function, index| {
                if (function.body != null and std.mem.eql(u8, graph.text(graph.declarationSourceName(function.declaration)), "uninit_slot_address"))
                    break @as(@import("global/graph.zig").GlobalFunctionId, @enumFromInt(index));
            } else return error.MissingEffectFunction;
            const publication = try publisher.inferFlow(id);
            try std.testing.expectEqual(@as(usize, 0), publication.inputs.len);
            try std.testing.expectEqual(@as(usize, 1), publication.outputs.len);
            try std.testing.expectEqual(@as(usize, 1), publication.effects.effects.items.len);
            const effect = &publication.effects.effects.items[0];
            try std.testing.expectEqual(@as(usize, 0), effect.checks.items.len);
            try std.testing.expect(effect.exitIsBooleanConstant(0, true));
            for ([_][]const u8{ "_require_allocation_slot_range", "_require_allocation_slot_index" }) |name| {
                const guard = for (graph.functions.items, 0..) |function, index| {
                    if (function.body != null and std.mem.eql(u8, graph.text(graph.declarationSourceName(function.declaration)), name))
                        break @as(@import("global/graph.zig").GlobalFunctionId, @enumFromInt(index));
                } else return error.MissingEffectFunction;
                const checked = try publisher.inferFlow(guard);
                try std.testing.expectEqual(@as(usize, 7), checked.inputs.len);
                try std.testing.expectEqual(@as(usize, 0), checked.outputs.len);
                const Effect = @import("safety/effect_summary.zig").EffectSummary;
                const generation: Effect.Value = .{ .generation = .{ .invocation = 0, .name = 0 } };
                const valid: [7]Effect.Value = .{ .{ .boolean = true }, .{ .boolean = false }, generation, .{ .custody = null }, generation, .{ .boolean = true }, .{ .boolean = true } };
                const binding = [_]u32{0} ** valid.len;
                var returns = false;
                var rejects = false;
                for (checked.effects.effects.items) |*alternative| {
                    var out: [7]Effect.Value = undefined;
                    if (try alternative.executeChecked(std.testing.allocator, &binding, &valid, &out, 1) == .normal) {
                        returns = true;
                        try std.testing.expectEqualDeep(valid, out);
                    }
                    var expired = valid;
                    expired[6] = .{ .boolean = false };
                    switch (try alternative.executeChecked(std.testing.allocator, &binding, &expired, &out, 1)) {
                        .normal => return error.AcceptedExpiredAllocation,
                        .failure => |diagnostic| {
                            rejects = true;
                            try std.testing.expectEqual(
                                @import("safety/relocation_effects.zig").ReducedRelocations.DiagnosticSite.read_backing_step,
                                checked.diagnostic_sites[@intFromEnum(diagnostic)].step,
                            );
                        },
                        .disabled => {},
                    }
                }
                try std.testing.expect(returns and rejects);
            }
        }
    }.check);
}

test "safety publishes checked allocation slot observations through core wrappers" {
    const a = std.testing.allocator;
    var environment = try Environment.init(a, std.testing.io);
    defer environment.deinit();
    _ = try environment.inspectModule(a, "tests/feature_tests/collections/22_dynamic_array_borrowed_index_string", null, struct {
        fn check(graph: *const @import("global/graph.zig").GlobalSemanticGraph) !void {
            const registry = @import("primitives/registry.zig");
            const summaries = @import("safety/summaries.zig");
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const work = arena.allocator();
            var engine = summaries.Engine.init(work);
            defer engine.deinit();
            var infer = @import("safety/summary_infer.zig").Infer.init(work, graph, &engine);
            defer infer.deinit();
            const reachability = @import("global/reachability.zig");
            const entry = for (graph.functions.items, 0..) |function, index| {
                if (std.mem.eql(u8, graph.text(graph.declarationSourceName(function.declaration)), "main") and function.body != null)
                    break @as(@import("global/graph.zig").GlobalFunctionId, @enumFromInt(index));
            } else return error.MissingEntry;
            var unit = try reachability.dependencyUnit(work, graph, &.{entry});
            defer unit.deinit();
            infer.unit = &unit;
            try infer.inferSafetySummariesFixedPoint();

            var primitive_seen = false;
            var wrapper_seen = false;
            for (graph.functions.items, 0..) |function, index| {
                if (!unit.contains(@enumFromInt(index))) continue;
                const name = graph.text(graph.declarationSourceName(function.declaration));
                if (function.safety_primitive == .establish_allocation_slot) {
                    const summary = engine.summaries.get(@enumFromInt(index)) orelse return error.MissingSlotSummary;
                    try std.testing.expectEqualDeep(registry.AllocationSlotTransfer.effect, summary.outputs[0]);
                    try std.testing.expectEqualDeep(registry.AllocationSlotTransfer.required_live_inputs, summary.required_live_inputs);
                    try std.testing.expect(!summary.unknown_access);
                    try std.testing.expectEqual(@as(usize, 1), summary.input_accesses.len);
                    const access = summary.input_accesses[0];
                    try std.testing.expectEqual(registry.AllocationSlotTransfer.backing_input, access.target.input_index);
                    try std.testing.expectEqual(.read, access.mode);
                    try std.testing.expectEqual(@as(usize, 0), access.target.projections.len);
                    try std.testing.expect(!access.backing);
                    primitive_seen = true;
                } else if (std.mem.eql(u8, name, "_trusted_dynamic_array_element_reference") and function.body != null and function.output_bindings.len == 1) {
                    const summary = engine.summaries.get(@enumFromInt(index)) orelse return error.MissingSlotWrapperSummary;
                    const relation = summary.outputs[0].reference_relation orelse return error.MissingSlotObservation;
                    try std.testing.expectEqual(registry.AllocationSlotTransfer.observation.grade, relation.grade);
                    try std.testing.expectEqual(@as(u32, 0), relation.source.input_index);
                    const backing = registry.AllocationSlotTransfer.observation.source.projections[1..];
                    const projections = relation.source.projections;
                    try std.testing.expect(projections.len > backing.len);
                    try std.testing.expectEqual(.dereference, std.meta.activeTag(projections[0]));
                    try std.testing.expectEqualDeep(backing, projections[projections.len - backing.len ..]);
                    try std.testing.expect(summary.outputs[0].input_owned_roots.len != 0);
                    // The explicit anchor is a borrowed field of the same
                    // allocation whose backing supplies the observation.
                    const anchor_field = 3;
                    const dependencies = summary.outputs[0].input_dependencies;
                    const retains_anchor = for (dependencies) |dependency| {
                        if (dependency.validity_only and !dependency.transfers_ownership and dependency.path.eql(.{
                            .input_index = relation.source.input_index,
                            .projections = &.{ projections[1], .{ .field = anchor_field } },
                        })) break true;
                    } else false;
                    try std.testing.expect(retains_anchor);
                    wrapper_seen = true;
                }
            }
            try std.testing.expect(primitive_seen);
            try std.testing.expect(wrapper_seen);
        }
    }.check);
}

test "safety effect graph infers retirement from the real relocation implementation" {
    const allocator = std.testing.allocator;
    var environment = try Environment.init(allocator, std.testing.io);
    defer environment.deinit();
    _ = try environment.inspectModule(allocator, "tests/feature_tests/polymorphism/173_virtual_relocates", null, struct {
        fn check(graph: *const @import("global/graph.zig").GlobalSemanticGraph) !void {
            const effects = @import("safety/effect_graph.zig");
            var summaries: @import("safety/effect_lowering.zig").RelocationSummaries = .{ .allocator = allocator, .graph = graph };
            defer summaries.deinit();
            for (graph.functions.items, 0..) |function, index| {
                if (function.body == null or !std.mem.eql(u8, graph.text(graph.declarationSourceName(function.declaration)), "_impl_transfer_Manager"))
                    continue;

                const summary = try summaries.infer(@enumFromInt(index));
                try std.testing.expectEqual(summary, try summaries.infer(@enumFromInt(index)));
                try std.testing.expectEqual(@as(usize, 2), summaries.entries.count());
                try std.testing.expectEqual(@as(usize, 1), summary.operations.items.len);
                const call = summary.operations.items[0].call;
                try std.testing.expectEqual(@as(usize, 1), call.summary.operations.items.len);
                const reduced = @import("safety/relocation_effects.zig").ReducedRelocations;
                var publisher = reduced.Publisher.init(allocator, graph);
                defer publisher.deinit();
                const callee_id = graph.node(call.site.?).content.function_call.callee;
                const caller = try publisher.infer(@enumFromInt(index));
                // The caller's inference publishes the callee on demand.
                try std.testing.expectEqual(@as(usize, 2), publisher.cache.count());
                try std.testing.expectEqual(@as(usize, 0), (try publisher.lowering.infer(callee_id)).operations.capacity);
                const callee = try publisher.infer(callee_id);
                try std.testing.expectEqual(@as(usize, 0), (try publisher.lowering.infer(@enumFromInt(index))).operations.capacity);
                try std.testing.expectEqual(caller, try publisher.infer(@enumFromInt(index)));
                try std.testing.expectEqual(@as(usize, 2), publisher.cache.count());
                try std.testing.expectEqual(caller.effect.checks.items.len, caller.diagnostic_sites.len);
                const callee_site = callee.diagnostic_sites[@intFromEnum(callee.effect.checks.items[0].origin.?)];
                const caller_site = caller.diagnostic_sites[@intFromEnum(caller.effect.checks.items[0].origin.?)];
                try std.testing.expectEqual(null, callee_site.call);
                try std.testing.expectEqual(call.site, caller_site.call);
                try std.testing.expectEqual(callee_site.operation, caller_site.operation);

                var input = [2]effects.State{ .occupied, .vacant };
                var round_trip: effects.CheckedWrites = .{};
                defer round_trip.deinit(allocator);
                const first: effects.Region = @enumFromInt(0);
                const second: effects.Region = @enumFromInt(1);
                try effects.stitchOracle(summary, allocator, &round_trip, &.{ first, second });
                try effects.stitchOracle(summary, allocator, &round_trip, &.{ second, first });
                var retired = [2]bool{ false, false };
                try std.testing.expectEqual(null, round_trip.applyWithAccess(&input, &retired, &.{ true, true }));
                try std.testing.expectEqual([2]effects.State{ .occupied, .vacant }, input);
                try std.testing.expectEqual([2]bool{ true, true }, retired);

                var effect: effects.CheckedWrites = .{};
                defer effect.deinit(allocator);
                try effects.stitchOracle(summary, allocator, &effect, &.{ first, second });
                for ([_][2]bool{ .{ false, true }, .{ true, false } }, 0..) |writable, denied| {
                    var untouched = [2]effects.State{ .occupied, .vacant };
                    var no_retirement = [2]bool{ false, false };
                    try std.testing.expectEqual(
                        @as(?effects.Region, @enumFromInt(denied)),
                        effect.applyWithAccess(&untouched, &no_retirement, &writable),
                    );
                    try std.testing.expectEqual([2]effects.State{ .occupied, .vacant }, untouched);
                    try std.testing.expectEqual([2]bool{ false, false }, no_retirement);
                }

                var aliased: effects.CheckedWrites = .{};
                defer aliased.deinit(allocator);
                const same: effects.Region = @enumFromInt(0);
                try effects.stitchOracle(summary, allocator, &aliased, &.{ same, same });
                for ([_]effects.State{ .occupied, .vacant }) |state| {
                    var storage = [1]effects.State{state};
                    var no_retirement = [1]bool{false};
                    try std.testing.expectEqual(@as(?effects.Region, same), aliased.applyWithAccess(&storage, &no_retirement, &.{true}));
                    try std.testing.expectEqual([1]bool{false}, no_retirement);
                    try std.testing.expectEqual(state, storage[0]);
                }
                return;
            }
            return error.MissingRelocation;
        }
    }.check);
}

test "safety effect graph projects relocation from a Virtual contract" {
    const allocator = std.testing.allocator;
    var environment = try Environment.init(allocator, std.testing.io);
    defer environment.deinit();
    _ = try environment.inspectModule(allocator, "tests/feature_tests/polymorphism/173_virtual_relocates", null, struct {
        fn check(graph: *const @import("global/graph.zig").GlobalSemanticGraph) !void {
            const effects = @import("safety/effect_graph.zig");
            for (graph.functions.items, 0..) |function, index| {
                if (function.body == null or !std.mem.eql(u8, graph.text(graph.declarationSourceName(function.declaration)), "transfer_owned"))
                    continue;

                var summaries: @import("safety/effect_lowering.zig").RelocationSummaries = .{ .allocator = allocator, .graph = graph };
                defer summaries.deinit();
                const summary = try summaries.infer(@enumFromInt(index));
                try std.testing.expectEqual(@as(usize, 1), summaries.entries.count());

                var effect: effects.CheckedWrites = .{};
                defer effect.deinit(allocator);
                try effects.stitchOracle(summary, allocator, &effect, &.{ @enumFromInt(0), @enumFromInt(1) });
                var storage = [2]effects.State{ .occupied, .vacant };
                var retired = [2]bool{ false, false };
                try std.testing.expectEqual(null, effect.applyWithAccess(&storage, &retired, &.{ true, true }));
                try std.testing.expectEqual([2]effects.State{ .vacant, .occupied }, storage);
                try std.testing.expectEqual([2]bool{ true, false }, retired);
                var reduced = try @import("safety/relocation_effects.zig").ReducedRelocations.init(allocator, summary);
                defer reduced.deinit(allocator);
                for ([_][2]effects.Region{
                    .{ @enumFromInt(0), @enumFromInt(1) },
                    .{ @enumFromInt(0), @enumFromInt(0) },
                }) |mapping| {
                    var baseline: effects.CheckedWrites = .{};
                    defer baseline.deinit(allocator);
                    try effects.stitchOracle(summary, allocator, &baseline, &mapping);
                    for (0..64) |entry| {
                        var occupied = [2]bool{ entry & 1 != 0, entry & 2 != 0 };
                        var observed = [2]bool{ entry & 4 != 0, entry & 8 != 0 };
                        const writable = [2]bool{ entry & 16 != 0, entry & 32 != 0 };
                        var expected_storage = [2]effects.State{
                            if (occupied[0]) .occupied else .vacant,
                            if (occupied[1]) .occupied else .vacant,
                        };
                        var expected_retired = [2]bool{ !observed[0], !observed[1] };
                        const expected = baseline.applyWithAccess(&expected_storage, &expected_retired, &writable) == null;
                        const before_occupied = occupied;
                        const before_observed = observed;
                        try std.testing.expectEqual(expected, try reduced.evaluateMapped(allocator, &mapping, &occupied, &writable, &observed));
                        for (0..2) |region| {
                            try std.testing.expectEqual(if (expected) expected_storage[region] == .occupied else before_occupied[region], occupied[region]);
                            try std.testing.expectEqual(if (expected) !expected_retired[region] else before_observed[region], observed[region]);
                        }
                    }
                }
                var occupied = [2]bool{ true, false };
                var observed = [2]bool{ true, true };
                const violation = (try reduced.evaluateDiagnostic(allocator, &occupied, &.{ false, true }, &observed)).?;
                const site = reduced.diagnostic_sites[violation];
                try std.testing.expect(graph.node(site.operation.?).content == .virtual_call);
                const aliased = [_]effects.Region{ @enumFromInt(0), @enumFromInt(0) };
                const separation = (try reduced.evaluateMappedDiagnostic(allocator, &aliased, &occupied, &.{ true, true }, &observed)).?;
                try std.testing.expectEqual(@import("safety/relocation_effects.zig").ReducedRelocations.DiagnosticSite.separation_step, reduced.diagnostic_sites[separation].step);
                const authority = (try reduced.evaluateMappedDiagnostic(allocator, &aliased, &occupied, &.{ false, true }, &observed)).?;
                try std.testing.expectEqual(violation, authority);
                return;
            }
            return error.MissingVirtualWrapper;
        }
    }.check);
}

test "safety effect graph derives a four-region interface from compiled calls" {
    const allocator = std.testing.allocator;
    var environment = try Environment.init(allocator, std.testing.io);
    defer environment.deinit();
    _ = try environment.inspectModule(allocator, "tests/feature_tests/polymorphism/173_virtual_relocates", null, struct {
        fn check(graph: *const @import("global/graph.zig").GlobalSemanticGraph) !void {
            for (graph.functions.items, 0..) |function, index| {
                if (function.body == null or !std.mem.eql(u8, graph.text(graph.declarationSourceName(function.declaration)), "forward_pair"))
                    continue;

                var summaries: @import("safety/effect_lowering.zig").RelocationSummaries = .{ .allocator = allocator, .graph = graph };
                defer summaries.deinit();
                const summary = try summaries.infer(@enumFromInt(index));
                try std.testing.expectEqual(@as(usize, 5), function.input.len);
                try std.testing.expectEqual(@as(usize, 4), summary.formals.len);
                try std.testing.expectEqual(@as(usize, 3), summaries.entries.count());

                var publication = try @import("safety/relocation_effects.zig").ReducedRelocations.init(allocator, summary);
                defer publication.deinit(allocator);
                var occupied = [4]bool{ true, true, false, false };
                var observed = [4]bool{ true, true, true, true };
                try std.testing.expect(try publication.evaluate(allocator, &occupied, &.{ true, true, true, true }, &observed));
                try std.testing.expectEqual([4]bool{ false, false, true, true }, occupied);
                try std.testing.expectEqual([4]bool{ false, false, true, true }, observed);
                return;
            }
            return error.MissingRelocationPair;
        }
    }.check);
}

test "sparse compositional graph matches inferred relocation effects against concrete storage" {
    const allocator = std.testing.allocator;
    var environment = try Environment.init(allocator, std.testing.io);
    defer environment.deinit();
    _ = try environment.inspectModule(allocator, "tests/feature_tests/polymorphism/173_virtual_relocates", null, struct {
        fn check(graph: *const @import("global/graph.zig").GlobalSemanticGraph) !void {
            const effects = @import("safety/effect_graph.zig");
            for (graph.functions.items) |function| {
                if (!std.mem.eql(u8, graph.text(graph.declarationSourceName(function.declaration)), "relocate_pair")) continue;
                const body = graph.blocks.items[@intFromEnum(function.body orelse continue)];
                for (graph.node_refs.items[body.nodes.start..][0..body.nodes.len]) |node| {
                    if (graph.node(node).content == .code_block) break;
                } else return error.MissingNestedRelocationBlock;
                break;
            } else return error.MissingRelocationPair;
            for (graph.functions.items, 0..) |function, index| {
                if (function.body == null or !std.mem.eql(u8, graph.text(graph.declarationSourceName(function.declaration)), "forward_pair"))
                    continue;

                var summaries: @import("safety/effect_lowering.zig").RelocationSummaries = .{ .allocator = allocator, .graph = graph };
                defer summaries.deinit();
                const summary = try summaries.infer(@enumFromInt(index));
                var reduced_memory = std.testing.FailingAllocator.init(allocator, .{});
                const reduced_allocator = reduced_memory.allocator();
                const reduced_start = std.Io.Clock.awake.now(std.testing.io);
                var reduced = try @import("safety/relocation_effects.zig").ReducedRelocations.init(reduced_allocator, summary);
                const reduced_time = reduced_start.durationTo(std.Io.Clock.awake.now(std.testing.io)).toNanoseconds();
                defer {
                    reduced.deinit(reduced_allocator);
                    std.debug.assert(reduced_memory.allocated_bytes == reduced_memory.freed_bytes);
                }
                if (@import("builtin").mode == .ReleaseSafe) std.debug.print("relocation publication: {d} ns, {d} allocations, {d} requested and {d} retained bytes\n", .{
                    reduced_time,                                                reduced_memory.allocations, reduced_memory.allocated_bytes,
                    reduced_memory.allocated_bytes - reduced_memory.freed_bytes,
                });

                const bindings = [_][4]effects.Region{
                    .{ @enumFromInt(0), @enumFromInt(1), @enumFromInt(2), @enumFromInt(3) },
                    .{ @enumFromInt(0), @enumFromInt(1), @enumFromInt(1), @enumFromInt(2) },
                    .{ @enumFromInt(0), @enumFromInt(0), @enumFromInt(1), @enumFromInt(2) },
                    .{ @enumFromInt(0), @enumFromInt(1), @enumFromInt(2), @enumFromInt(2) },
                };
                for (bindings, 0..) |mapping, binding_index| {
                    var baseline: effects.CheckedWrites = .{};
                    defer baseline.deinit(allocator);
                    try effects.stitchOracle(summary, allocator, &baseline, &mapping);
                    const width: usize = if (binding_index == 0) 4 else 3;
                    for (0..(@as(usize, 1) << @intCast(3 * width))) |bits| {
                        var occupied: [4]bool = undefined;
                        var observed: [4]bool = undefined;
                        var writable: [4]bool = undefined;
                        var storage: [4]effects.State = undefined;
                        var retired: [4]bool = undefined;
                        for (0..width) |slot| {
                            occupied[slot] = bits & (@as(usize, 1) << @intCast(slot)) != 0;
                            observed[slot] = bits & (@as(usize, 1) << @intCast(slot + width)) != 0;
                            writable[slot] = bits & (@as(usize, 1) << @intCast(slot + 2 * width)) != 0;
                            storage[slot] = if (occupied[slot]) .occupied else .vacant;
                            retired[slot] = !observed[slot];
                        }
                        const expected = baseline.applyWithAccess(storage[0..width], retired[0..width], writable[0..width]) == null;
                        var before_occupied: [4]bool = undefined;
                        @memcpy(before_occupied[0..width], occupied[0..width]);
                        var before_observed: [4]bool = undefined;
                        @memcpy(before_observed[0..width], observed[0..width]);
                        try std.testing.expectEqual(expected, try reduced.evaluateMapped(allocator, &mapping, occupied[0..width], writable[0..width], observed[0..width]));
                        if (expected) {
                            for (0..width) |slot| {
                                try std.testing.expectEqual(storage[slot] == .occupied, occupied[slot]);
                                try std.testing.expectEqual(!retired[slot], observed[slot]);
                            }
                        } else {
                            try std.testing.expectEqualSlices(bool, before_occupied[0..width], occupied[0..width]);
                            try std.testing.expectEqualSlices(bool, before_observed[0..width], observed[0..width]);
                        }
                    }
                }
                var occupancy = [4]bool{ true, true, false, false };
                var observed = [4]bool{ true, true, true, true };
                try std.testing.expect(try reduced.evaluate(allocator, &occupancy, &.{ true, true, true, true }, &observed));
                try std.testing.expectEqual([4]bool{ false, false, true, true }, occupancy);
                try std.testing.expectEqual([4]bool{ false, false, true, true }, observed);

                occupancy = .{ true, true, false, false };
                observed = .{ true, true, true, true };
                try std.testing.expect(!try reduced.evaluate(allocator, &occupancy, &.{ true, true, true, false }, &observed));
                try std.testing.expectEqual([4]bool{ true, true, false, false }, occupancy);
                try std.testing.expectEqual([4]bool{ true, true, true, true }, observed);
                const first = try reduced.evaluateDiagnostic(allocator, &occupancy, &.{ false, true, true, true }, &observed);
                const second = try reduced.evaluateDiagnostic(allocator, &occupancy, &.{ true, false, true, true }, &observed);
                try std.testing.expect(first != null and second != null and first != second);
                const first_site = reduced.diagnostic_sites[first.?];
                const second_site = reduced.diagnostic_sites[second.?];
                try std.testing.expectEqual(first_site.step, second_site.step);
                try std.testing.expect(first_site.operation != null and second_site.operation != null);
                try std.testing.expect(first_site.call != null and second_site.call != null);
                try std.testing.expect(first_site.call != second_site.call);
                try std.testing.expect(graph.node(first_site.call.?).content == .function_call);
                try std.testing.expect(graph.node(second_site.call.?).content == .function_call);
                try std.testing.expectEqual(first, try reduced.evaluateDiagnostic(
                    allocator,
                    &occupancy,
                    &.{ false, false, true, true },
                    &observed,
                ));
                return;
            }
            return error.MissingRelocationPair;
        }
    }.check);
}

test "sparse compositional graph publishes temporal invalidation from a Virtual contract" {
    const allocator = std.testing.allocator;
    var environment = try Environment.init(allocator, std.testing.io);
    defer environment.deinit();
    _ = try environment.inspectModule(allocator, "tests/feature_tests/polymorphism/82_virtual_safety_contract_invalidate_input", null, struct {
        fn check(graph: *const @import("global/graph.zig").GlobalSemanticGraph) !void {
            const effects = @import("safety/effect_graph.zig");
            const reduced_effects = @import("safety/relocation_effects.zig");
            for (graph.functions.items, 0..) |function, index| {
                if (function.body == null or !std.mem.eql(u8, graph.text(graph.declarationSourceName(function.declaration)), "apply_edit"))
                    continue;

                var summaries: @import("safety/effect_lowering.zig").RelocationSummaries = .{ .allocator = allocator, .graph = graph };
                defer summaries.deinit();
                const summary = try summaries.infer(@enumFromInt(index));
                var publication = try reduced_effects.ReducedRelocations.init(allocator, summary);
                defer publication.deinit(allocator);
                for (0..64) |bits| {
                    const initial = [2]bool{ bits & 1 != 0, bits & 2 != 0 };
                    const writable = [2]bool{ bits & 4 != 0, bits & 8 != 0 };
                    const observed = [2]bool{ bits & 16 != 0, bits & 32 != 0 };
                    const expected = initial[0] and initial[1] and writable[0] and writable[1];
                    var occupancy = initial;
                    var observation = observed;
                    const diagnostic = try publication.evaluateDiagnostic(allocator, &occupancy, &writable, &observation);
                    try std.testing.expectEqual(expected, diagnostic == null);
                    try std.testing.expectEqual(initial, occupancy);
                    try std.testing.expectEqual(if (expected) [2]bool{ false, false } else observed, observation);
                    if (diagnostic) |id| {
                        const first_failure: usize = if (initial[0] and writable[0]) 1 else 0;
                        const site = publication.diagnostic_sites[id];
                        try std.testing.expectEqual(@as(u32, if (writable[first_failure]) 1 else 0), site.step);
                        try std.testing.expect(graph.node(site.operation.?).content == .virtual_call);
                    }
                }
                // A caller can bind both formal targets to the same storage.
                // The reduced effect must preserve occupancy and renew that
                // one generation, regardless of how many formals observe it.
                const aliased: [2]effects.Region = .{ @enumFromInt(0), @enumFromInt(0) };
                for (0..8) |bits| {
                    const initialized = bits & 1 != 0;
                    const writable = bits & 2 != 0;
                    const observed = bits & 4 != 0;
                    var occupancy = [1]bool{initialized};
                    var observation = [1]bool{observed};
                    const accepted = try publication.evaluateMapped(allocator, &aliased, &occupancy, &.{writable}, &observation);
                    try std.testing.expectEqual(initialized and writable, accepted);
                    try std.testing.expectEqual(initialized, occupancy[0]);
                    try std.testing.expectEqual(observed and !accepted, observation[0]);
                }
                const core = @import("safety/effect_summary.zig").EffectSummary;
                const entry = [_]core.Value{
                    .{ .boolean = true },
                    .{ .boolean = true },
                    .{ .generation = .{ .invocation = 0, .name = 7 } },
                    .{ .custody = 70 },
                    .{ .boolean = true },
                    .{ .boolean = true },
                    .{ .generation = .{ .invocation = 0, .name = 8 } },
                    .{ .custody = 80 },
                };
                var first: [entry.len]core.Value = undefined;
                var second: [entry.len]core.Value = undefined;
                const mapping = @import("safety/relocation_semantics.zig").mapping;
                try std.testing.expectEqualDeep(core.Outcome.normal, try publication.effect.executeChecked(allocator, &mapping, &entry, &first, 1));
                try std.testing.expectEqualDeep(core.Outcome.normal, try publication.effect.executeChecked(allocator, &mapping, &first, &second, 2));
                for ([_]usize{ 2, 6 }) |port| {
                    try std.testing.expect(!std.meta.eql(entry[port].generation, first[port].generation));
                    try std.testing.expect(!std.meta.eql(first[port].generation, second[port].generation));
                }
                try std.testing.expect(!std.meta.eql(second[2].generation, second[6].generation));
                return;
            }
            return error.MissingVirtualWrapper;
        }
    }.check);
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

test "sparse compositional graph publishes divergence after a real relocation call" {
    const allocator = std.testing.allocator;
    var environment = try Environment.init(allocator, std.testing.io);
    defer environment.deinit();
    _ = try environment.check(.{
        .name = "relocation_then_abort",
        .files = &.{.{ .path = "main.rg", .code =
        \\stop := (.occupied: $&Int32, .vacant: $&Int32, .flag: Bool) -> () {
        \\    while true {
        \\        relocate(occupied, vacant)
        \\        relocate(vacant, occupied)
        \\        continue
        \\    }
        \\}
        \\transfer_then_stop := (.source: $&Int32, .destination: $&Int32) -> () {
        \\    while true {
        \\        while true { break }
        \\        if false { continue }
        \\        relocate(source, destination)
        \\        break
        \\    }
        \\    stop(destination, source, true)
        \\    unsupported_local := 4
        \\}
        \\main := () -> () {
        \\    source :: Int32 = 1
        \\    destination : Int32
        \\    transfer_then_stop($&source, $&destination)
        \\}
        }},
        .check_graph = struct {
            fn check(graph: *const @import("global/graph.zig").GlobalSemanticGraph) !void {
                const Reduced = @import("safety/relocation_effects.zig").ReducedRelocations;
                var publisher = Reduced.Publisher.init(allocator, graph);
                defer publisher.deinit();
                const loop_id = for (graph.functions.items, 0..) |function, index| {
                    if (function.body != null and std.mem.eql(u8, graph.text(graph.declarationSourceName(function.declaration)), "stop"))
                        break @as(@import("global/graph.zig").GlobalFunctionId, @enumFromInt(index));
                } else return error.MissingLoop;
                const loop = try publisher.infer(loop_id);
                try std.testing.expect(!loop.effect.has_normal_exit);
                try std.testing.expectEqual(@as(usize, 0), loop.effect.outputs.items.len);
                var loop_occupancy = [2]bool{ true, false };
                var loop_observed = [2]bool{ true, true };
                try std.testing.expectError(error.NoNormalExit, loop.evaluateDiagnostic(allocator, &loop_occupancy, &.{ true, true }, &loop_observed));
                const alias_binding = [_]@import("safety/effect_lowering.zig").Region{ @enumFromInt(0), @enumFromInt(0) };
                const violation = (try loop.evaluateMappedDiagnostic(allocator, &alias_binding, &loop_occupancy, &.{ true, true }, &loop_observed)).?;
                try std.testing.expectEqual(Reduced.DiagnosticSite.separation_step, loop.diagnostic_sites[violation].step);
                for (graph.functions.items, 0..) |function, index| {
                    if (function.body == null or !std.mem.eql(u8, graph.text(graph.declarationSourceName(function.declaration)), "transfer_then_stop")) continue;
                    const publication = try publisher.infer(@enumFromInt(index));
                    try std.testing.expect(!publication.effect.has_normal_exit);
                    var occupancy = [2]bool{ true, false };
                    var observed = [2]bool{ true, true };
                    try std.testing.expectError(error.NoNormalExit, publication.evaluateDiagnostic(allocator, &occupancy, &.{ true, true }, &observed));
                    try std.testing.expectEqual([2]bool{ true, false }, occupancy);
                    try std.testing.expectEqual([2]bool{ true, true }, observed);
                    try std.testing.expect((try publication.evaluateDiagnostic(allocator, &occupancy, &.{ false, true }, &observed)) != null);
                    return;
                }
                return error.MissingRelocation;
            }
        }.check,
    });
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
        \\    destination : Int32
        \\    fixed($&source, $&destination)
        \\    other :: Int32 = 2
        \\    vacant : Int32
        \\    transfer_copy($&other, $&vacant)
        \\    projected_source :: Int32 = 3
        \\    projected_vacant : Int32
        \\    forward_projected($&projected_source, $&projected_vacant)
        \\}
        }},
        .check_graph = struct {
            fn check(graph: *const @import("global/graph.zig").GlobalSemanticGraph) !void {
                const Reduced = @import("safety/relocation_effects.zig").ReducedRelocations;
                const Effect = @import("safety/effect_summary.zig").EffectSummary;
                var publisher = Reduced.Publisher.init(allocator, graph);
                defer publisher.deinit();
                const function = for (graph.functions.items, 0..) |item, index| {
                    if (item.body != null and std.mem.eql(u8, graph.text(graph.declarationSourceName(item.declaration)), "forward"))
                        break @as(@import("global/graph.zig").GlobalFunctionId, @enumFromInt(index));
                } else return error.MissingRelocation;
                const publication = try publisher.inferFlow(function);
                try std.testing.expectEqual(publication, try publisher.inferFlow(function));
                try std.testing.expectEqual(@as(usize, 2), publisher.flows.count());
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
                            try std.testing.expectEqual(Reduced.DiagnosticSite.separation_step, site.step);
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
                const Reduced = @import("safety/relocation_effects.zig").ReducedRelocations;
                var publisher = Reduced.Publisher.init(allocator, graph);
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
                const Reduced = @import("safety/relocation_effects.zig").ReducedRelocations;
                var publisher = Reduced.Publisher.init(allocator, graph);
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
                const Reduced = @import("safety/relocation_effects.zig").ReducedRelocations;
                var publisher = Reduced.Publisher.init(allocator, graph);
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
        \\MaybeNestedOwner: Type = (..empty, ..some(.value: NestedOwner))
        \\return_maybe_owner := (.source: MaybeNestedOwner) -> (.result: MaybeNestedOwner) {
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
        \\    optional_owner: MaybeNestedOwner = ..some(.value = ~nested_result)
        \\    forwarded_owner := return_maybe_owner(~optional_owner)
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
                const Reduced = @import("safety/relocation_effects.zig").ReducedRelocations;
                const Effect = @import("safety/effect_summary.zig").EffectSummary;
                var publisher = Reduced.Publisher.init(allocator, graph);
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
                    try std.testing.expectEqual(@as(usize, 7), publication.inputs.len);
                    for ([_]?usize{ null, 4, 5, 0, 6 }, [_]?u32{
                        null,
                        Reduced.DiagnosticSite.read_generation_step,
                        Reduced.DiagnosticSite.read_authority_step,
                        Reduced.DiagnosticSite.read_occupancy_step,
                        Reduced.DiagnosticSite.read_backing_step,
                    }) |input_index, expected_failure| {
                        var entry = valid;
                        if (input_index) |index| {
                            entry[index] = if (index == 4)
                                .{ .generation = .{ .invocation = 0, .name = 1 } }
                            else
                                .{ .boolean = false };
                        }
                        var reached: usize = 0;
                        for (publication.effects.effects.items) |*effect| {
                            var output: [valid.len]Effect.Value = undefined;
                            switch (try effect.executeChecked(allocator, &mapping, &entry, &output, 1)) {
                                .disabled => continue,
                                .normal => {
                                    try std.testing.expect(expected_failure == null);
                                    try std.testing.expect(output[7].boolean);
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
                                    try std.testing.expectEqual(Reduced.DiagnosticSite.write_occupancy_step, store_effect.diagnostic_sites[@intFromEnum(id)].step);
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
                var discard_entry = valid;
                discard_entry[7] = .{ .reference_origin = 0 };
                // The input remains observed even when its returned copy is discarded.
                discard_entry[6] = .{ .boolean = false };
                var rejected_discard = false;
                for (discard_effect.effects.effects.items) |*effect| {
                    var output: [8]Effect.Value = undefined;
                    switch (try effect.executeChecked(allocator, &([_]u32{0} ** output.len), &discard_entry, &output, 1)) {
                        .disabled => {},
                        .normal => return error.ExpectedReadFailure,
                        .failure => |id| {
                            try std.testing.expectEqual(Reduced.DiagnosticSite.read_backing_step, discard_effect.diagnostic_sites[@intFromEnum(id)].step);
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
                    try std.testing.expectEqual(@as(usize, 20), reference_effect.ports.len);
                    var reference_mapping: [20]u32 = undefined;
                    var reference_entry: [20]Effect.Value = undefined;
                    var result: [20]Effect.Value = undefined;
                    for ([_]bool{ true, false }) |flag| {
                        for (reference_effect.ports, &reference_mapping, &reference_entry) |port, *mapped, *slot| {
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
                            switch (try effect.executeChecked(allocator, &reference_mapping, &reference_entry, &result, 1)) {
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
                    try std.testing.expectEqual(@as(usize, 10), owner_effect.inputs.len);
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
                        var output: [15]Effect.Value = undefined;
                        var regions: [15]u32 = undefined;
                        var owner_entry: [15]Effect.Value = undefined;
                        for (effect.ports, &regions, &owner_entry, 0..) |port, *mapped, *slot, coordinate| {
                            const is_input = coordinate < owner_effect.inputs.len;
                            mapped.* = port.region;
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
                        try std.testing.expectEqualDeep([_]Effect.Value{ custody, occupied, provenance, observed, empty }, output[10..15].*);
                        owner_entry[0] = vacant;
                        owner_entry[1] = empty;
                        switch (try effect.executeChecked(allocator, &regions, &owner_entry, &output, 1)) {
                            .failure => |id| try std.testing.expectEqual(Reduced.DiagnosticSite.move_occupancy_step, owner_effect.diagnostic_sites[@intFromEnum(id)].step),
                            else => return error.ExpectedMoveFailure,
                        }
                    }
                    try std.testing.expect(normal_owner_exit);
                    for ([_][]const u8{ "return_nested_owner", "relay_owning_choice", "return_maybe_owner" }, [_]usize{ 5, 14, 7 }) |name, output_count| {
                        const function = for (graph.functions.items, 0..) |item, index| {
                            if (item.body != null and std.mem.eql(u8, graph.text(graph.declarationSourceName(item.declaration)), name))
                                break @as(@import("global/graph.zig").GlobalFunctionId, @enumFromInt(index));
                        } else return error.MissingEffectFunction;
                        const publication = try publisher.inferFlow(function);
                        try std.testing.expectEqual(output_count, publication.outputs.len);
                        try std.testing.expect(publication.provesExactMovedInput(publication.inputs[0].binding));
                        if (output_count == 14) {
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
                                region.* = port.region;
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
                                if (port.property.kind == .reference_origin and port.projections[0].variant == variant)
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
                        var output: [10]Effect.Value = undefined;
                        var regions: [10]u32 = undefined;
                        var drop_entry: [10]Effect.Value = undefined;
                        for (effect.ports, &regions, &drop_entry) |port, *mapped, *slot| {
                            mapped.* = port.region;
                            slot.* = switch (port.kind) {
                                .value_custody => custody,
                                .custody => vacant,
                                .reference_origin => provenance,
                                .generation, .generation_snapshot => observed,
                                else => occupied,
                            };
                        }
                        switch (try effect.executeChecked(allocator, &regions, &drop_entry, &output, 1)) {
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
                            try std.testing.expectEqual(Reduced.DiagnosticSite.read_authority_step, diagnostic.step);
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
                    .{ .aliases = false, .failure = Reduced.DiagnosticSite.read_occupancy_step },
                    .{ .aliases = true, .writable = false, .failure = Reduced.DiagnosticSite.write_authority_step },
                    .{ .aliases = true, .backing = false, .failure = Reduced.DiagnosticSite.write_backing_step },
                    .{ .aliases = true, .stale = true, .failure = Reduced.DiagnosticSite.read_generation_step },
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
                const Reduced = @import("safety/relocation_effects.zig").ReducedRelocations;
                var publisher = Reduced.Publisher.init(allocator, graph);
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
    _ = try environment.check(.{
        .name = "cleanup_requires_borrowed_storage",
        .files = &.{.{ .path = "main.rg", .code = prefix ++ "\n    .deinit = (.self: $&Owner) -> () { self&.number = self&.borrow& }\n" ++ suffix }},
        .diagnostic = .{ .message = "does not yet support the reachable cleanup effects" },
    });
}

test "production compositional safety rejects cleanup outside the owned receiver" {
    const allocator = std.testing.allocator;
    var environment = try Environment.init(allocator, std.testing.io);
    defer environment.deinit();
    _ = try environment.check(.{
        .name = "nonlocal_cleanup_effect",
        .files = &.{.{ .path = "main.rg", .code =
        \\counter :: Int32 = 0
        \\Owner := (.number: Int32)
        \\implement Deinit#(Owner) (
        \\    .deinit = (.self: $&Owner) -> () { counter = counter + 1 }
        \\)
        \\main := () -> () {
        \\    value: Owner = (.number = 7)
        \\}
        }},
        .diagnostic = .{ .message = "does not yet support the reachable cleanup effects" },
    });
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
                var publisher = @import("safety/relocation_effects.zig").ReducedRelocations.Publisher.init(std.testing.allocator, graph);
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
            \\    editor := Virtual#(Editor)($&cell)
            \\    write($&editor, 0)
            \\    copy :: Virtual#(Editor) = editor
            \\    second := copy
            \\    status_code = read(&second)
            \\}
        }},
    });
    _ = try environment.check(.{
        .name = "virtual_receiver_through_calls",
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
            \\}
        }},
    });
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
        .diagnostic = .{ .message = "does not yet support the effects in this function body", .marker = "alias :: &Int32" },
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
        .diagnostic = .{ .message = "cannot prove that a local value is initialized" },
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
                const Reduced = @import("safety/relocation_effects.zig").ReducedRelocations;
                var publisher = Reduced.Publisher.init(allocator, graph);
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
        .diagnostic = .{ .message = "cannot prove that a local value is initialized" },
    });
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
    const implementation =
        \\    }
        \\)
        \\implement Maker#(Factory) (
        \\    .create = (.self: &Factory, .success: Bool) -> (.result: Outcome) {
        \\        if success {
        \\            value: Owner = (.number = 7)
        \\            result = ..some ~value
        \\        } else {
        \\            result = ..none
        \\        }
        \\    }
        \\)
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
                const Reduced = @import("safety/relocation_effects.zig").ReducedRelocations;
                const Effect = @import("safety/effect_summary.zig").EffectSummary;
                const function = for (graph.functions.items, 0..) |item, index| {
                    if (item.body != null and std.mem.eql(u8, graph.text(graph.declarationSourceName(item.declaration)), "make"))
                        break @as(@import("global/graph.zig").GlobalFunctionId, @enumFromInt(index));
                } else return error.MissingEffectFunction;
                var publisher = Reduced.Publisher.init(allocator, graph);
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
