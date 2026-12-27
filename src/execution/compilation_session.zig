const std = @import("std");
const sema = @import("../4_semantics/global/semantizer.zig");
const module_sg = @import("../4_semantics/module/graph.zig");
const diagnostics_mod = @import("../1_base/diagnostic.zig");
const bytecode = @import("../5_codegen/bytecode/bytecode.zig");
var next_namespace = std.atomic.Value(u64).init(0);

fn allocateNamespace() !bytecode.SessionNamespace {
    var next = next_namespace.load(.monotonic);
    while (true) {
        if (next == std.math.maxInt(u64)) return error.CompilationNamespaceLimit;
        next = next_namespace.cmpxchgWeak(next, next + 1, .monotonic, .monotonic) orelse return @enumFromInt(next);
    }
}

const Safety = @import("../4_semantics/safety/compositional_checker.zig").Checker;

pub const CheckedUnit = struct {
    annotations: @import("../4_semantics/safety/annotations.zig").Annotations = .{},
    graph: *const @import("../4_semantics/global/graph.zig").GlobalSemanticGraph,
    stats: sema.Stats,
    unit: ?*const @import("../4_semantics/global/reachability.zig").FunctionSet = null,

    fn deinit(self: *CheckedUnit, allocator: std.mem.Allocator) void {
        self.annotations.deinit(allocator);
        self.* = undefined;
    }
};

/// Owns one incremental semantic graph. Checked candidates borrow its stable
/// identities; executable units never retain a historical graph snapshot.
/// Initialize in final storage before preparing candidates. ModuleSG prefixes
/// and their immutable source metadata are borrowed and must outlive this owner.
/// VM storage and execution are separate: preparing a candidate executes no
/// submission body, although explicit compile-time requests may be evaluated.
pub const CompilationSession = struct {
    allocator: std.mem.Allocator,
    semantic: *sema.Session,
    revision: u64 = 0,
    namespace: bytecode.SessionNamespace,

    pub const Candidate = struct {
        allocator: std.mem.Allocator,
        owner: *const CompilationSession,
        revision: u64,
        semantic: ?*sema.Session,
        transaction: ?sema.Session.Transaction = null,
        checked: ?*CheckedUnit,
        is_exit: bool = false,
        entry: ?@import("../4_semantics/global/graph.zig").GlobalFunctionId = null,

        pub fn deinit(self: *Candidate) void {
            if (self.checked) |checked| {
                checked.deinit(self.allocator);
                self.allocator.destroy(checked);
            }
            if (self.transaction) |*transaction| transaction.deinit();
            self.* = undefined;
        }
    };

    /// Unpublished construction state for source loading and staged selection. It
    /// cannot execute or publish until ordinary finalization produces a Candidate.
    pub const Draft = struct {
        owner: *const CompilationSession,
        revision: u64,
        semantic: ?*sema.Session,
        transaction: ?sema.Session.Transaction = null,

        pub fn deinit(self: *Draft) void {
            if (self.transaction) |*transaction| transaction.deinit();
            self.* = undefined;
        }

        /// Finalize only newly loaded modules; accepted descriptors stay in the
        /// semantic session and never need a source-owned staging prefix.
        pub fn finishUnit(self: *Draft, modules: []const module_sg.ModuleSemanticGraph, diagnostics: *diagnostics_mod.Diagnostics) !Candidate {
            return self.owner.finishPreparation(self, modules, diagnostics, null, null, false);
        }

        pub fn finishContinuation(self: *Draft, modules: []const module_sg.ModuleSemanticGraph, diagnostics: *diagnostics_mod.Diagnostics, function: @import("../4_semantics/global/graph.zig").GlobalFunctionId) !Candidate {
            return self.owner.finishPreparation(self, modules, diagnostics, function, null, false);
        }

        pub fn finishDefinitions(self: *Draft, modules: []const module_sg.ModuleSemanticGraph, diagnostics: *diagnostics_mod.Diagnostics) !Candidate {
            return self.owner.finishPreparation(self, modules, diagnostics, null, null, true);
        }

        pub fn finishExit(self: *Draft, modules: []const module_sg.ModuleSemanticGraph, diagnostics: *diagnostics_mod.Diagnostics, function: @import("../4_semantics/global/graph.zig").GlobalFunctionId, bindings: []const @import("../4_semantics/global/graph.zig").GlobalBindingId) !Candidate {
            return self.owner.finishPreparation(self, modules, diagnostics, function, bindings, false);
        }
    };

    pub fn beginPreparation(self: *const CompilationSession, diagnostics: *diagnostics_mod.Diagnostics) !Draft {
        if (diagnostics.hasErrors()) return error.Reported;
        var transaction = try self.semantic.beginTransaction();
        errdefer transaction.deinit();
        self.semantic.options.diagnostics = diagnostics;
        self.semantic.resolvers.constructors.diagnostics = diagnostics;
        return .{ .owner = self, .revision = self.revision, .semantic = self.semantic, .transaction = transaction };
    }

    pub fn init(allocator: std.mem.Allocator, modules: []const module_sg.ModuleSemanticGraph, options: sema.Options) !CompilationSession {
        const semantic = try allocator.create(sema.Session);
        errdefer allocator.destroy(semantic);
        try semantic.init(allocator, modules, options);
        errdefer semantic.deinit();
        try semantic.advance();
        return .{ .allocator = allocator, .semantic = semantic, .namespace = try allocateNamespace() };
    }

    /// Fork a prepared module template, retaining its graph identities and
    /// lexical namespaces. The template's borrowed modules must outlive us.
    pub fn initPrepared(allocator: std.mem.Allocator, template: *const sema.Session, diagnostics: *diagnostics_mod.Diagnostics) !CompilationSession {
        const semantic = try allocator.create(sema.Session);
        errdefer allocator.destroy(semantic);
        try template.fork(semantic, allocator, diagnostics);
        errdefer semantic.deinit();
        return .{ .allocator = allocator, .semantic = semantic, .namespace = try allocateNamespace() };
    }

    pub fn deinit(self: *CompilationSession) void {
        self.semantic.deinit();
        self.allocator.destroy(self.semantic);
        self.* = undefined;
    }

    pub fn prepare(self: *const CompilationSession, modules: []const module_sg.ModuleSemanticGraph, diagnostics: *diagnostics_mod.Diagnostics) !Candidate {
        return self.prepareImpl(modules, diagnostics, null, null, false);
    }

    /// Prepare a checked input/output-free command with the accepted temporal
    /// state. The source coordinator supplies its finalized command scope.
    pub fn prepareContinuation(self: *const CompilationSession, modules: []const module_sg.ModuleSemanticGraph, diagnostics: *diagnostics_mod.Diagnostics, function: @import("../4_semantics/global/graph.zig").GlobalFunctionId) !Candidate {
        return self.prepareImpl(modules, diagnostics, function, null, false);
    }

    /// The loader supplies an empty command scope. Cleanup is selected from
    /// accepted ownership evidence and checked against accepted temporal facts.
    pub fn prepareExit(self: *const CompilationSession, modules: []const module_sg.ModuleSemanticGraph, diagnostics: *diagnostics_mod.Diagnostics, function: @import("../4_semantics/global/graph.zig").GlobalFunctionId, bindings: []const @import("../4_semantics/global/graph.zig").GlobalBindingId) !Candidate {
        return self.prepareImpl(modules, diagnostics, function, bindings, false);
    }

    /// Export declarations from explicitly submitted definition modules into
    /// the interactive namespace. Imported ordinary modules retain their normal
    /// visibility. The source coordinator appends dependencies first and the
    /// submitted definition module last.
    pub fn prepareDefinitions(self: *const CompilationSession, modules: []const module_sg.ModuleSemanticGraph, diagnostics: *diagnostics_mod.Diagnostics) !Candidate {
        return self.prepareImpl(modules, diagnostics, null, null, true);
    }

    fn prepareImpl(self: *const CompilationSession, modules: []const module_sg.ModuleSemanticGraph, diagnostics: *diagnostics_mod.Diagnostics, continuation: ?@import("../4_semantics/global/graph.zig").GlobalFunctionId, exit_bindings: ?[]const @import("../4_semantics/global/graph.zig").GlobalBindingId, definitions: bool) !Candidate {
        var draft = try self.beginPreparation(diagnostics);
        defer draft.deinit();
        const previous_modules = self.semantic.modules.len;
        if (modules.len < previous_modules) return error.InvalidSemanticModuleViews;
        return self.finishPreparation(&draft, modules[previous_modules..], diagnostics, continuation, exit_bindings, definitions);
    }

    fn finishPreparation(self: *const CompilationSession, draft: *Draft, modules: []const module_sg.ModuleSemanticGraph, diagnostics: *diagnostics_mod.Diagnostics, continuation: ?@import("../4_semantics/global/graph.zig").GlobalFunctionId, exit_bindings: ?[]const @import("../4_semantics/global/graph.zig").GlobalBindingId, definitions: bool) !Candidate {
        if (diagnostics.hasErrors()) return error.Reported;
        if (draft.owner != self or draft.revision != self.revision) return error.StaleCompilationCandidate;
        const candidate = draft.semantic orelse return error.StaleCompilationCandidate;
        const previous_modules = candidate.modules.len;
        const total_modules = std.math.add(usize, previous_modules, modules.len) catch return error.InvalidSemanticModuleViews;
        // A source batch ends with its submission module. Earlier new modules
        // are ordinary dependencies, not interactive namespace participants.
        if ((definitions or continuation != null) and modules.len != 0) {
            const namespace = try candidate.resolvers.core.sessionNamespace();
            try namespace.modules.append(self.allocator, @enumFromInt(total_modules - 1));
        }
        try candidate.appendNewModules(modules);
        if (definitions and modules.len != 0) {
            const graph = &candidate.relocation.graph;
            const exported = &(try candidate.resolvers.core.sessionNamespace()).declarations;
            for (graph.modules.items[total_modules - 1 ..], total_modules - 1..) |module, module_index| {
                declarations: for (module.declarations.start..module.declarations.start + module.declarations.len) |raw| {
                    const declaration = graph.declarations.items[raw];
                    if (declaration.kind != .function and declaration.kind != .type and declaration.kind != .contract_type and declaration.kind != .import_alias) continue;
                    // Inline implementation bodies have private identities, not
                    // source-level names to export or compare across submissions.
                    for (candidate.modules[module_index].semantic.parameterized_storage.contract_operations.items) |operation| {
                        if (operation.function == .module and @intFromEnum(operation.function.module) == raw - module.declarations.start)
                            continue :declarations;
                    }
                    const name = graph.text(declaration.name);
                    for (exported.items) |previous| if (std.mem.eql(u8, graph.text(graph.declaration(previous).name), name)) return error.DuplicateSessionDeclaration;
                    for (candidate.resolvers.expressions.session_bindings.items) |binding| if (std.mem.eql(u8, graph.text(graph.binding(binding).name), name)) return error.DuplicateSessionDeclaration;
                    try exported.append(self.allocator, @enumFromInt(raw));
                }
            }
        }
        if (continuation) |function| {
            if (exit_bindings) |bindings| try candidate.prepareExitScope(function, bindings) else try candidate.prepareContinuationScope(function);
        }
        try candidate.advance();
        if (continuation) |function| try candidate.retainContinuationBindings(function);
        var checked = try checkUnit(candidate, self.allocator, diagnostics, continuation);
        errdefer checked.deinit(self.allocator);
        const checked_unit = try self.allocator.create(CheckedUnit);
        checked_unit.* = checked;
        const transaction = draft.transaction;
        draft.transaction = null;
        draft.semantic = null;
        return .{ .allocator = self.allocator, .owner = self, .revision = self.revision, .semantic = candidate, .transaction = transaction, .checked = checked_unit, .is_exit = exit_bindings != null, .entry = continuation };
    }

    /// Publish only after every fallible preparation and lowering step succeeds.
    /// Executable descriptors have already copied their required proofs. They
    /// borrow the shared graph object, never this temporary checked candidate.
    pub fn accept(self: *CompilationSession, candidate: *Candidate) !void {
        const measurement = if (self.semantic.resolvers.core.scan_profile) |collector| collector.begin(.semantic_publication) else null;
        defer if (measurement) |m| m.finish(false);
        if (candidate.owner != self or candidate.revision != self.revision or candidate.semantic != self.semantic or candidate.transaction == null or candidate.checked == null)
            return error.StaleCompilationCandidate;
        if (self.revision == std.math.maxInt(u64)) return error.CompilationRevisionLimit;
        candidate.transaction.?.commit();
        candidate.transaction = null;
        // Evaluation preserves this work queue until its transaction commits.
        self.semantic.relocation.graph.comptime_requests.clearRetainingCapacity();
        const checked = candidate.checked.?;
        checked.deinit(self.allocator);
        self.allocator.destroy(checked);
        self.revision += 1;
        candidate.semantic = null;
        candidate.checked = null;
    }

    pub fn acceptDefinitions(self: *CompilationSession, candidate: *Candidate) !void {
        if (candidate.entry != null or candidate.is_exit) return error.InvalidDefinitionCandidate;
        return self.accept(candidate);
    }
};

// Finalization and checking operate in the caller's coordinated transaction.
// The graph stays owned by Session; only execution proofs belong to this unit.
fn checkUnit(semantic: *sema.Session, allocator: std.mem.Allocator, diagnostics: *diagnostics_mod.Diagnostics, continuation: ?@import("../4_semantics/global/graph.zig").GlobalFunctionId) !CheckedUnit {
    const stats = try semantic.completeUnit();
    const measurement = if (semantic.resolvers.core.scan_profile) |profile| profile.begin(.checking) else null;
    defer if (measurement) |m| m.finish(false);
    const graph = &semantic.relocation.graph;
    const unit: ?*const @import("../4_semantics/global/reachability.zig").FunctionSet = if (semantic.reachable) |*selected| selected else null;
    var safety = Safety.init(allocator, diagnostics, graph);
    defer safety.deinit();
    if (continuation) |function| {
        return safety.reject(graph.declaration(graph.function(function).declaration).source, "persistent execution sessions");
    }
    try @import("comptime.zig").resolve(allocator, graph, diagnostics);
    try semantic.stabilizePropagation();
    try safety.analyzeProgram(semantic.options.selected_test_name, unit, semantic.requests.items);
    // The candidate owns the proofs produced for this exact revision.
    // The publisher's scratch state dies here, before bytecode lowering.
    const annotations = safety.annotations;
    safety.annotations = .{};
    return .{ .graph = graph, .stats = stats, .unit = unit, .annotations = annotations };
}

test "compilation session publishes checked candidates and rejects stale revisions" {
    const a = std.testing.allocator;
    var diagnostics = try diagnostics_mod.Diagnostics.init(&a, &.{});
    defer diagnostics.deinit();
    var first: module_sg.ModuleSemanticGraph = .{ .module_dir = try a.dupe(u8, "first") };
    defer first.deinit(a);
    try first.semantic.types.append(a, .{ .resolved = .{ .builtin = .Int32 } });
    var second: module_sg.ModuleSemanticGraph = .{ .module_dir = try a.dupe(u8, "second") };
    defer second.deinit(a);
    try second.semantic.types.append(a, .{ .resolved = .{ .builtin = .UInt8 } });
    const modules = [_]module_sg.ModuleSemanticGraph{ first, second };
    var session = try CompilationSession.init(a, modules[0..1], .{});
    defer session.deinit();
    var independent = try CompilationSession.init(a, &.{}, .{});
    defer independent.deinit();
    const namespace = session.namespace;
    try std.testing.expect(namespace != independent.namespace);
    var candidate = try session.prepare(&modules, &diagnostics);
    defer candidate.deinit();
    try std.testing.expectError(error.ActiveSemanticTransaction, session.prepare(&modules, &diagnostics));
    try std.testing.expectError(error.ActiveSemanticTransaction, session.beginPreparation(&diagnostics));
    try std.testing.expectEqual(@as(usize, 2), session.semantic.modules.len);
    try std.testing.expectEqual(@as(u64, 0), session.revision);
    try session.accept(&candidate);
    try std.testing.expectEqual(@as(usize, 2), session.semantic.modules.len);
    try std.testing.expectEqual(@as(u64, 1), session.revision);
    try std.testing.expectError(error.StaleCompilationCandidate, session.accept(&candidate));
    var next = try session.prepare(&modules, &diagnostics);
    defer next.deinit();
    try session.accept(&next);
    try std.testing.expectEqual(@as(usize, 2), session.semantic.relocation.graph.modules.items.len);
    try std.testing.expectEqual(@as(u64, 2), session.revision);
    try std.testing.expectEqual(namespace, session.namespace);
}

fn sourceModule(allocator: std.mem.Allocator, source: []const u8, diagnostics: *diagnostics_mod.Diagnostics) !module_sg.ModuleSemanticGraph {
    var tokenizer = @import("../2_tokens/tokenizer.zig").Tokenizer.init(allocator, diagnostics, source, @enumFromInt(0));
    defer tokenizer.deinit();
    _ = try tokenizer.tokenize();
    var syntaxer = @import("../3_syntax/syntaxer.zig").Syntaxer.initFile(allocator, @import("../3_syntax/syntax_tree.zig").FileSyntaxTree.initOwnedTokens(@enumFromInt(0), tokenizer.takeTokens()), source, diagnostics);
    defer syntaxer.deinit();
    var tree = try syntaxer.parse();
    defer tree.deinit(allocator);
    return (try @import("../4_semantics/module/semantizer.zig").build(allocator, "submission", &.{.{ .path = "submission/main.rg", .tree = &tree, .source = source }})).graph;
}

test "compilation session rejects unsafe source without publishing definitions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source = "escape := () -> (.result: &Int32) { value ::= 7\n result = &value }\n";
    const files = [_]@import("../1_base/source_files.zig").SourceFile{.{ .path = "submission/main.rg", .code = source }};
    var diagnostics = try diagnostics_mod.Diagnostics.init(&a, &files);
    defer diagnostics.deinit();
    var module = try sourceModule(a, source, &diagnostics);
    defer module.deinit(a);
    var session = try CompilationSession.init(a, &.{}, .{});
    defer session.deinit();
    const saved = session.semantic.relocation.graph.checkpoint();
    try std.testing.expectError(error.Reported, session.prepare(&.{module}, &diagnostics));
    try std.testing.expect(diagnostics.hasErrors());
    var local_escape = false;
    for (diagnostics.list.items) |diagnostic| {
        if (std.mem.indexOf(u8, diagnostic.msg, "observation depends on storage that cannot escape this function") != null) local_escape = true;
    }
    try std.testing.expect(local_escape);
    try std.testing.expectEqualDeep(saved, session.semantic.relocation.graph.checkpoint());
    try std.testing.expectEqual(@as(u64, 0), session.revision);
    diagnostics.list.clearRetainingCapacity();
    var retry = try session.prepare(&.{}, &diagnostics);
    defer retry.deinit();
    try session.accept(&retry);
    try std.testing.expectEqual(@as(u64, 1), session.revision);
}

fn prepareWithAllocationFailures(allocator: std.mem.Allocator) !void {
    const a = std.testing.allocator;
    var diagnostics = try diagnostics_mod.Diagnostics.init(&a, &.{});
    defer diagnostics.deinit();
    var module: module_sg.ModuleSemanticGraph = .{ .module_dir = try a.dupe(u8, "candidate") };
    defer module.deinit(a);
    try module.semantic.types.append(a, .{ .resolved = .{ .builtin = .Int32 } });
    var session = try CompilationSession.init(allocator, &.{}, .{});
    defer session.deinit();
    var candidate = try session.prepare(&.{module}, &diagnostics);
    defer candidate.deinit();
    session.accept(&candidate) catch |err| {
        try std.testing.expectEqual(@as(u64, 0), session.revision);
        try std.testing.expectEqual(@as(usize, 1), session.semantic.modules.len);
        try std.testing.expect(session.semantic.transaction_active);
        try std.testing.expect(candidate.semantic != null and candidate.checked != null);
        return err;
    };
    try std.testing.expectEqual(@as(u64, 1), session.revision);
    try std.testing.expect(candidate.semantic == null and candidate.checked == null);
}

test "compilation session preparation and acceptance release allocation failures" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, prepareWithAllocationFailures, .{});
}

test "compilation session shares one graph across executable publications" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source = "identity := (.value: Int32) -> (.result: Int32) { result = value }\n";
    const files = [_]@import("../1_base/source_files.zig").SourceFile{.{ .path = "submission/main.rg", .code = source }};
    var diagnostics = try diagnostics_mod.Diagnostics.init(&a, &files);
    defer diagnostics.deinit();
    var modules: std.ArrayList(module_sg.ModuleSemanticGraph) = .empty;
    defer {
        for (modules.items) |*module| module.deinit(a);
        modules.deinit(a);
    }
    try modules.append(a, try sourceModule(a, source, &diagnostics));
    var session = try CompilationSession.init(a, &.{}, .{});
    defer session.deinit();
    var first = try session.prepare(modules.items, &diagnostics);
    defer first.deinit();
    try session.accept(&first);
    const graph = &session.semantic.relocation.graph;
    var compiler = try @import("../5_codegen/bytecode/lower.zig").Lower.init(a, graph, .{});
    // This fixture has no ownership transitions to lower.
    const program = try compiler.compile(@enumFromInt(0));
    // Grow semantic pools after bytecode captured the graph. Old units must
    // still verify and execute, even though their tables predate these IDs.
    const function_capacity = graph.functions.capacity;
    for (0..24) |index| {
        const extra = try std.fmt.allocPrint(a, "extra_{d} := () -> (.result: Int32) {{ result = 7 }}", .{index});
        try modules.append(a, try sourceModule(a, extra, &diagnostics));
        var next = try session.prepare(modules.items, &diagnostics);
        defer next.deinit();
        try session.accept(&next);
    }
    try std.testing.expect(graph == &session.semantic.relocation.graph);
    try std.testing.expect(graph.functions.capacity > function_capacity);
    try std.testing.expect(program.graph == graph);
    try std.testing.expect(program.functions.len < graph.functions.items.len);
    const execution = @import("vm.zig");
    var context = execution.Context.init(a, 1_000_000);
    defer context.deinit();
    var old_vm = try execution.Vm.initShared(a, program, .{}, &context);
    defer old_vm.deinit();
    const previous = try old_vm.invoke(@enumFromInt(0), &.{.{ .integer = 42 }});
    const identity = context.storage.context;
    var current_compiler = try @import("../5_codegen/bytecode/lower.zig").Lower.init(a, &session.semantic.relocation.graph, .{});
    const current_program = try current_compiler.compile(@enumFromInt(0));
    var current_vm = try execution.Vm.initShared(a, current_program, .{}, &context);
    defer current_vm.deinit();
    const result = try current_vm.invoke(@enumFromInt(0), previous);
    try std.testing.expectEqual(@as(i128, 42), result[0].integer);
    try std.testing.expectEqual(identity, context.storage.context);
}

test "compositional production safety checks closed entries and distinguishes missing support" {
    const a = std.testing.allocator;
    const cases = [_]struct { source: []const u8, message: ?[]const u8 }{
        .{
            .source = "helper := () -> (.result: Int32 = 0) {}\n" ++
                "main := () -> (.status_code: Int32) { status_code = helper() }",
            .message = null,
        },
        .{
            .source = "main := () -> (.status_code: Int32) {}",
            .message = "cannot prove that a local value is initialized",
        },
        .{
            .source = "main := () -> (.status_code: Int32) { status_code = main() }",
            .message = "does not yet support recursive function effects",
        },
    };
    for (cases) |case| {
        var messages = std.heap.ArenaAllocator.init(a);
        defer messages.deinit();
        const diagnostic_allocator = messages.allocator();
        var diagnostics = try diagnostics_mod.Diagnostics.init(&diagnostic_allocator, &.{});
        defer diagnostics.deinit();
        var module = try sourceModule(a, case.source, &diagnostics);
        defer module.deinit(a);
        var session = try CompilationSession.init(a, &.{}, .{});
        defer session.deinit();
        if (case.message) |message| {
            try std.testing.expectError(error.Reported, session.prepare(&.{module}, &diagnostics));
            try std.testing.expectEqual(@as(usize, 1), diagnostics.list.items.len);
            try std.testing.expect(std.mem.indexOf(u8, diagnostics.list.items[0].msg, message) != null);
            try std.testing.expect(!session.semantic.transaction_active);
        } else {
            var candidate = try session.prepare(&.{module}, &diagnostics);
            defer candidate.deinit();
            try session.accept(&candidate);
            try std.testing.expectEqual(@as(u64, 1), session.revision);
        }
    }
}

test "persistent execution is rejected before publication" {
    const a = std.testing.allocator;
    var messages = std.heap.ArenaAllocator.init(a);
    defer messages.deinit();
    const diagnostic_allocator = messages.allocator();
    var diagnostics = try diagnostics_mod.Diagnostics.init(&diagnostic_allocator, &.{});
    defer diagnostics.deinit();
    var module = try sourceModule(a, "command := () -> () {}", &diagnostics);
    defer module.deinit(a);
    var session = try CompilationSession.init(a, &.{}, .{ .exhaustive_function_bodies = false });
    defer session.deinit();
    try std.testing.expectError(error.Reported, session.prepareContinuation(&.{module}, &diagnostics, @enumFromInt(0)));
    try std.testing.expectEqual(@as(u64, 0), session.revision);
    try std.testing.expect(!session.semantic.transaction_active);
}

test "continuation scopes retain direct owners and clean nested owners" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        "Deinit#(.T: Type): Contract = (.deinit: (.self: $&T) -> ())\n" ++
        "Resource: Type = ()\n" ++
        "implement Deinit#(Resource) (.deinit = (.self: $&Resource) -> () {})\n" ++
        "command := () -> () { retained: Resource = ()\n { temporary: Resource = () } }\n" ++
        "exit_command := () -> () {}\n";
    const files = [_]@import("../1_base/source_files.zig").SourceFile{.{ .path = "submission/main.rg", .code = source }};
    var diagnostics = try diagnostics_mod.Diagnostics.init(&a, &files);
    defer diagnostics.deinit();
    var module = try sourceModule(a, source, &diagnostics);
    defer module.deinit(a);
    // This isolated fixture supplies its own standard Deinit identity.
    module.is_bundled_core = true;
    const modules = [_]module_sg.ModuleSemanticGraph{module};
    var session = try CompilationSession.init(a, &.{}, .{ .exhaustive_function_bodies = false });
    defer session.deinit();
    // Resolve the command's relocated function identity from its declaration.
    const command = for (module.declarations.items) |declaration| {
        if (std.mem.eql(u8, module.text(declaration.name), "command")) break declaration.function_id.?;
    } else return error.MissingCommand;
    var candidate = try session.prepareContinuation(&modules, &diagnostics, @enumFromInt(@intFromEnum(command)));
    defer candidate.deinit();
    const graph = candidate.checked.?.graph;
    var persistent_cleanup: usize = 0;
    var temporary_cleanup: usize = 0;
    for (graph.blocks.items) |block| {
        for (graph.node_refs.items[block.nodes.start..][0..block.nodes.len]) |node| {
            if (graph.node(node).content != .auto_deinit_binding) continue;
            const cleanup = graph.auto_deinits.items[@intFromEnum(graph.node(node).content.auto_deinit_binding)];
            const name = graph.text(graph.binding(cleanup.ownerBinding().?).name);
            if (std.mem.eql(u8, name, "retained")) persistent_cleanup += 1;
            if (std.mem.eql(u8, name, "temporary")) temporary_cleanup += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 0), persistent_cleanup);
    try std.testing.expectEqual(@as(usize, 1), temporary_cleanup);
    const binding = for (graph.bindings.items, 0..) |record, index| {
        if (std.mem.eql(u8, graph.text(record.name), "retained")) break @as(@import("../4_semantics/global/graph.zig").GlobalBindingId, @enumFromInt(index));
    } else return error.MissingBinding;
    const exit_function = for (module.declarations.items) |declaration| {
        if (std.mem.eql(u8, module.text(declaration.name), "exit_command")) break declaration.function_id.?;
    } else return error.MissingExitCommand;
    var runtime = @import("session.zig").Session.init(a, &session, .{});
    defer runtime.deinit();
    try runtime.executeCommand(&candidate);
    const stored = runtime.context.storage.frames.items[@intFromEnum(runtime.context.bindings.get(binding).?)];
    try std.testing.expect(stored.cleanup_flags[0]);
    var exit = try session.prepareExit(&modules, &diagnostics, @enumFromInt(@intFromEnum(exit_function)), &.{binding});
    defer exit.deinit();
    const exit_graph = exit.checked.?.graph;
    const exit_body = exit_graph.blocks.items[@intFromEnum(exit_graph.functions.items[@intFromEnum(exit_function)].body.?)];
    try std.testing.expect(exit_body.nodes.len != 0);
    const first = exit_graph.node_refs.items[exit_body.nodes.start];
    try std.testing.expect(exit_graph.node(first).content == .auto_deinit_binding);
    try std.testing.expectEqual(binding, exit_graph.auto_deinits.items[@intFromEnum(exit_graph.node(first).content.auto_deinit_binding)].ownerBinding().?);
    try runtime.executeCommand(&exit);
    try std.testing.expectEqual(.fresh, runtime.context.state);
    try std.testing.expectError(error.InvalidSafetyContinuation, session.prepareExit(&modules, &diagnostics, @enumFromInt(@intFromEnum(command)), &.{binding}));
}

test "execution session publishes commands and runs checked exit before reset" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source = "command := () -> () { retained: Int32 = 42 }\nexit_command := () -> () {}\n";
    const files = [_]@import("../1_base/source_files.zig").SourceFile{.{ .path = "submission/main.rg", .code = source }};
    var diagnostics = try diagnostics_mod.Diagnostics.init(&a, &files);
    defer diagnostics.deinit();
    var module = try sourceModule(a, source, &diagnostics);
    defer module.deinit(a);
    const modules = [_]module_sg.ModuleSemanticGraph{module};
    var compiler = try CompilationSession.init(a, &.{}, .{ .exhaustive_function_bodies = false });
    defer compiler.deinit();
    var runtime = @import("session.zig").Session.init(a, &compiler, .{});
    defer runtime.deinit();
    var command = try compiler.prepareContinuation(&modules, &diagnostics, @enumFromInt(0));
    defer command.deinit();
    const checked = command.checked.?.graph;
    const binding = for (checked.bindings.items, 0..) |record, index| {
        if (std.mem.eql(u8, checked.text(record.name), "retained")) break @as(@import("../4_semantics/global/graph.zig").GlobalBindingId, @enumFromInt(index));
    } else return error.MissingBinding;
    const layouts = [_]bytecode.SessionBinding{.{ .binding = binding, .ty = checked.binding(binding).ty }};
    try std.testing.expectError(error.InvalidExitCommand, runtime.executeExit(&command, @enumFromInt(0), &layouts));
    try std.testing.expectEqual(@as(u64, 0), compiler.revision);
    try runtime.execute(&command, @enumFromInt(0), &layouts);
    try std.testing.expectEqual(@as(u64, 1), compiler.revision);
    const frame = runtime.context.bindings.get(binding).?;
    const stored = try runtime.context.storage.slots(frame);
    try std.testing.expectEqual(@as(i128, 42), (try stored.get(0)).integer);
    var exit = try compiler.prepareExit(&modules, &diagnostics, @enumFromInt(1), &.{binding});
    defer exit.deinit();
    try runtime.executeExit(&exit, @enumFromInt(1), &layouts);
    try std.testing.expectEqual(.fresh, runtime.context.state);
    try std.testing.expectEqual(@as(usize, 0), runtime.context.bindings.count());
    try std.testing.expectEqual(@as(u64, 2), compiler.revision);
}

test "execution session resolves accepted bindings in later command modules" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const first_source = "command := () -> () { retained :: Int32 = 42 }\n";
    const second_source = "update := () -> () { retained = 7 }\n";
    const files = [_]@import("../1_base/source_files.zig").SourceFile{.{ .path = "submission/main.rg", .code = first_source }};
    var diagnostics = try diagnostics_mod.Diagnostics.init(&a, &files);
    defer diagnostics.deinit();
    var first = try sourceModule(a, first_source, &diagnostics);
    defer first.deinit(a);
    var second = try sourceModule(a, second_source, &diagnostics);
    defer second.deinit(a);
    const modules = [_]module_sg.ModuleSemanticGraph{ first, second };
    var compiler = try CompilationSession.init(a, &.{}, .{ .exhaustive_function_bodies = false });
    defer compiler.deinit();
    var runtime = @import("session.zig").Session.init(a, &compiler, .{});
    defer runtime.deinit();
    var command = try compiler.prepareContinuation(modules[0..1], &diagnostics, @enumFromInt(0));
    defer command.deinit();
    const binding = command.semantic.?.resolvers.expressions.session_bindings.items[0];
    const layouts = [_]bytecode.SessionBinding{.{ .binding = binding, .ty = command.checked.?.graph.binding(binding).ty }};
    try runtime.execute(&command, @enumFromInt(0), &layouts);
    var update = try compiler.prepareContinuation(&modules, &diagnostics, @enumFromInt(first.functions.items.len));
    defer update.deinit();
    try runtime.execute(&update, @enumFromInt(first.functions.items.len), &layouts);
    const stored = try runtime.context.storage.slots(runtime.context.bindings.get(binding).?);
    try std.testing.expectEqual(@as(i128, 7), (try stored.get(0)).integer);
}

fn publishDefinitionWithAllocationFailures(allocator: std.mem.Allocator) !void {
    const a = std.testing.allocator;
    const source =
        "Deinit#(.T: Type): Contract = (.deinit: (.self: $&T) -> ())\n" ++
        "Resource: Type = ()\n" ++
        "implement Deinit#(Resource) (.deinit = (.self: $&Resource) -> () {})\n" ++
        "answer := () -> () { resource :: Resource = ()\n deinit(.self = $&resource) }\n" ++
        "main := () -> () {}\n";
    var diagnostic_arena = std.heap.ArenaAllocator.init(a);
    defer diagnostic_arena.deinit();
    const diagnostic_allocator = diagnostic_arena.allocator();
    const files = [_]@import("../1_base/source_files.zig").SourceFile{.{ .path = "submission/main.rg", .code = source }};
    var diagnostics = try diagnostics_mod.Diagnostics.init(&diagnostic_allocator, &files);
    defer diagnostics.deinit();
    var module = try sourceModule(a, source, &diagnostics);
    defer module.deinit(a);
    module.is_bundled_core = true;
    var session = try CompilationSession.init(allocator, &.{module}, .{});
    defer session.deinit();
    const declarations = &session.semantic.relocation.graph;
    const answer: @import("../4_semantics/global/graph.zig").GlobalFunctionId = for (declarations.functions.items, 0..) |function, index| {
        if (std.mem.eql(u8, declarations.text(declarations.declaration(function.declaration).name), "answer"))
            break @enumFromInt(index);
    } else return error.MissingHelper;
    var draft = try session.beginPreparation(&diagnostics);
    defer draft.deinit();
    try draft.semantic.?.includeExecutionRoot(answer);
    var candidate = try draft.finishDefinitions(&.{}, &diagnostics);
    defer candidate.deinit();
    try std.testing.expect(candidate.checked != null);
    const graph = candidate.checked.?.graph;
    var consumed: usize = 0;
    for (graph.nodes.items, 0..) |node, index| if (node.content == .function_call) {
        if (candidate.checked.?.annotations.call(@enumFromInt(index)).consumes_auto_deinit) |cleanup| {
            _ = graph.node(cleanup);
            consumed += 1;
        }
    };
    try std.testing.expectEqual(@as(usize, 1), consumed);
    try session.acceptDefinitions(&candidate);
    try std.testing.expectEqual(@as(u64, 1), session.revision);
    try std.testing.expect(session.semantic.relocation.graph.functions.items.len != 0);
}

test "definition publication owns checked annotations and releases failure paths" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, publishDefinitionWithAllocationFailures, .{});
}

test "unit selection retains dormant bodies and checks them when selected later" {
    const a = std.testing.allocator;
    var diagnostic_arena = std.heap.ArenaAllocator.init(a);
    defer diagnostic_arena.deinit();
    const diagnostic_allocator = diagnostic_arena.allocator();
    var diagnostics = try diagnostics_mod.Diagnostics.init(&diagnostic_allocator, &.{});
    defer diagnostics.deinit();
    var module = try sourceModule(a,
        \\unused := () -> (.result: &Int32) {
        \\    local :: Int32 = 7
        \\    result = &local
        \\}
        \\main := () -> (.status_code: Int32) { status_code = 0 }
    , &diagnostics);
    defer module.deinit(a);
    var session = try CompilationSession.init(a, &.{module}, .{ .diagnostics = &diagnostics, .exhaustive_function_bodies = false });
    defer session.deinit();
    var candidate = try session.prepare(&.{module}, &diagnostics);
    defer candidate.deinit();
    const checked = candidate.checked.?;
    var dormant: ?@import("../4_semantics/global/graph.zig").GlobalFunctionId = null;
    for (checked.graph.functions.items, 0..) |function, index| {
        if (!std.mem.eql(u8, checked.graph.text(checked.graph.declaration(function.declaration).name), "unused")) continue;
        dormant = @enumFromInt(index);
        try std.testing.expect(function.body != null);
        try std.testing.expect(!checked.unit.?.contains(dormant.?));
    }
    try std.testing.expect(dormant != null);
    try std.testing.expect(!diagnostics.hasErrors());
    try session.accept(&candidate);
    {
        var draft = try session.beginPreparation(&diagnostics);
        defer draft.deinit();
        try draft.semantic.?.includeExecutionRoot(dormant.?);
        try std.testing.expectError(error.Reported, draft.finishDefinitions(&.{}, &diagnostics));
        try std.testing.expect(diagnostics.hasErrors());
        try std.testing.expectEqualStrings("observation depends on storage that cannot escape this function", diagnostics.list.items[0].msg);
    }
    try std.testing.expectEqual(@as(usize, 0), session.semantic.requests.items.len);
    try std.testing.expect(!session.semantic.reachable.?.contains(dormant.?));
    try std.testing.expect(session.semantic.relocation.graph.function(dormant.?).body != null);
}

test "unit selection preserves pending binding types for later materialization" {
    const a = std.testing.allocator;
    var diagnostics = try diagnostics_mod.Diagnostics.init(&a, &.{});
    defer diagnostics.deinit();
    var module = try sourceModule(a,
        \\identity := #(.T: Type) (.value: T) -> (.result: T) { result = value }
        \\helper := () -> (.result: Int32) {
        \\    local ::= identity#(.T: Int32)(.value = 7)
        \\    result = local
        \\}
        \\main := () -> (.status_code: Int32) { status_code = 0 }
    , &diagnostics);
    defer module.deinit(a);
    var session = try CompilationSession.init(a, &.{module}, .{ .diagnostics = &diagnostics, .exhaustive_function_bodies = false });
    defer session.deinit();
    var candidate = try session.prepare(&.{module}, &diagnostics);
    defer candidate.deinit();
    const checked = candidate.checked.?;
    const helper: @import("../4_semantics/global/graph.zig").GlobalFunctionId = for (checked.graph.functions.items, 0..) |function, raw| {
        if (std.mem.eql(u8, checked.graph.text(checked.graph.declaration(function.declaration).name), "helper")) break @enumFromInt(raw);
    } else return error.MissingHelper;
    try std.testing.expect(checked.graph.hasUnresolvedBindingTypes());
    var pending: ?@import("../4_semantics/global/graph.zig").GlobalBindingId = null;
    for (checked.graph.bindings.items, 0..) |binding, raw| {
        if (!std.mem.eql(u8, checked.graph.text(binding.name), "local")) continue;
        pending = @enumFromInt(raw);
        try std.testing.expect(checked.graph.isBindingTypeUnresolved(pending.?));
        try std.testing.expect(!checked.unit.?.containsBinding(pending.?));
    }
    try std.testing.expect(pending != null);
    const verify = @import("../4_semantics/global/verify.zig");
    try verify.verifyUnit(checked.graph, checked.unit.?);
    try std.testing.expectError(error.InvalidGlobalSemanticGraph, verify.verifyGlobal(checked.graph));
    var invalid_unit = try checked.unit.?.clone(a);
    defer invalid_unit.deinit();
    try invalid_unit.bindings.put(pending.?, {});
    try std.testing.expectError(error.InvalidGlobalSemanticGraph, verify.verifyUnit(checked.graph, &invalid_unit));
    try session.accept(&candidate);
    const stable_semantic = session.semantic;
    const saved_graph = session.semantic.relocation.graph.checkpoint();
    var rejected_draft = try session.beginPreparation(&diagnostics);
    defer rejected_draft.deinit();
    try std.testing.expect(rejected_draft.semantic.? == stable_semantic);
    try rejected_draft.semantic.?.includeExecutionRoot(helper);
    var rejected = try rejected_draft.finishDefinitions(&.{}, &diagnostics);
    try std.testing.expect(!session.semantic.relocation.graph.isBindingTypeUnresolved(pending.?));
    rejected.deinit();
    try std.testing.expect(session.semantic == stable_semantic);
    try std.testing.expect(session.semantic.relocation.graph.isBindingTypeUnresolved(pending.?));
    try std.testing.expectEqualDeep(saved_graph, session.semantic.relocation.graph.checkpoint());
    var draft = try session.beginPreparation(&diagnostics);
    defer draft.deinit();
    try draft.semantic.?.includeExecutionRoot(helper);
    var selected = try draft.finishDefinitions(&.{}, &diagnostics);
    defer selected.deinit();
    try std.testing.expect(selected.checked.?.unit.?.contains(helper));
    try std.testing.expectEqualSlices(@TypeOf(helper), &.{helper}, selected.semantic.?.requests.items);
    try std.testing.expect(!selected.checked.?.graph.isBindingTypeUnresolved(pending.?));
    try std.testing.expect(selected.checked.?.graph == &session.semantic.relocation.graph);
    try std.testing.expect(selected.semantic.?.relocation.graph.checkpoint().function_rewrites_len != 0);
    try session.accept(&selected);
    try std.testing.expectEqual(@as(usize, 0), session.semantic.relocation.graph.checkpoint().function_rewrites_len);
    try std.testing.expect(!diagnostics.hasErrors());
}

test "virtual signature completion is stable across repeated unit preparation" {
    const a = std.testing.allocator;
    var diagnostics = try diagnostics_mod.Diagnostics.init(&a, &.{});
    defer diagnostics.deinit();
    var module = try sourceModule(a,
        \\Readable#(.Source: Type): Contract = (.read: (.source: &Source) -> (.result: Int32) where {})
        \\Box := (.value: Int32)
        \\implement Readable#(Box) (.read = (.source: &Box) -> (.result: Int32) { result = source&.value })
        \\main := () -> (.status_code: Int32 = 0) {
        \\    box :: Box = (.value = 42)
        \\    erased ::= Virtual#(.contract: Readable)(.value = &box)
        \\    status_code = Readable#().read(&erased).result
        \\}
    , &diagnostics);
    defer module.deinit(a);
    var session: sema.Session = undefined;
    try session.init(a, &.{module}, .{ .diagnostics = &diagnostics, .exhaustive_function_bodies = false });
    defer session.deinit();
    try session.advance();
    try session.resolvers.contracts.closeVirtualMethodRegistries();
    const graph = &session.relocation.graph;
    try std.testing.expect(graph.virtual_registries.items.len != 0);
    const signature = graph.virtual_registries.items[0];
    try std.testing.expect(signature.contract_input_count != null);
    try std.testing.expect(signature.safety_contract != null);
    const saved = graph.checkpoint();
    try session.resolvers.contracts.closeVirtualMethodRegistries();
    try std.testing.expectEqualDeep(saved, graph.checkpoint());
    try std.testing.expectEqualDeep(signature, graph.virtual_registries.items[0]);
    // Pool growth must not turn a completed descriptor into a new per-unit
    // implementation table or require updating existing references.
    for (0..64) |_| try graph.functions.append(a, graph.functions.items[0]);
    const grown = graph.checkpoint();
    try session.resolvers.contracts.closeVirtualMethodRegistries();
    try std.testing.expectEqualDeep(grown, graph.checkpoint());
    try std.testing.expectEqualDeep(signature, graph.virtual_registries.items[0]);
    try std.testing.expect(!diagnostics.hasErrors());
}

test "semantic unit completion keeps the same graph open for later roots" {
    const a = std.testing.allocator;
    var diagnostics = try diagnostics_mod.Diagnostics.init(&a, &.{});
    defer diagnostics.deinit();
    var module = try sourceModule(a,
        \\identity := #(.T: Type) (.value: T) -> (.result: T) { result = value }
        \\helper := () -> (.result: Int32) {
        \\    local ::= identity#(.T: Int32)(.value = 7)
        \\    result = local
        \\}
        \\main := () -> (.status_code: Int32 = 0) {}
    , &diagnostics);
    defer module.deinit(a);
    var session: sema.Session = undefined;
    try session.init(a, &.{module}, .{ .diagnostics = &diagnostics, .exhaustive_function_bodies = false });
    defer session.deinit();
    try session.advance();
    _ = try session.completeUnit();
    const graph = &session.relocation.graph;
    try std.testing.expect(graph.hasUnresolvedBindingTypes());
    try std.testing.expect(!graph.constructionStateEmpty());
    const saved = graph.checkpoint();
    _ = try session.completeUnit();
    try std.testing.expectEqualDeep(saved, graph.checkpoint());
    const helper: @import("../4_semantics/global/graph.zig").GlobalFunctionId = for (graph.functions.items, 0..) |function, raw| {
        if (std.mem.eql(u8, graph.text(graph.declaration(function.declaration).name), "helper")) break @enumFromInt(raw);
    } else return error.MissingHelper;
    const body = graph.function(helper).body;
    try session.includeExecutionRoot(helper);
    try session.advance();
    _ = try session.completeUnit();
    try std.testing.expectEqual(body, graph.function(helper).body);
    try std.testing.expect(!graph.hasUnresolvedBindingTypes());
    try @import("../4_semantics/global/verify.zig").verifyGlobal(graph);
    var result = try session.finish();
    defer result.deinit(a);
    try std.testing.expectEqual(body, result.graph.function(helper).body);
    try std.testing.expect(result.graph.constructionStateEmpty());
    try std.testing.expect(!diagnostics.hasErrors());
}

test "compilation units do not inherit preceding command roots" {
    const a = std.testing.allocator;
    var diagnostics = try diagnostics_mod.Diagnostics.init(&a, &.{});
    defer diagnostics.deinit();
    var module = try sourceModule(a,
        \\first := () -> () { first_value :: Int32 = 7 }
        \\second := () -> () { second_value :: Int32 = 42 }
    , &diagnostics);
    defer module.deinit(a);
    var session = try CompilationSession.init(a, &.{module}, .{ .diagnostics = &diagnostics, .exhaustive_function_bodies = false, .root_selection = .requests_only });
    defer session.deinit();
    const graph = &session.semantic.relocation.graph;
    const first: @import("../4_semantics/global/graph.zig").GlobalFunctionId = for (graph.functions.items, 0..) |function, raw| {
        if (std.mem.eql(u8, graph.text(graph.declaration(function.declaration).name), "first")) break @enumFromInt(raw);
    } else return error.MissingFirst;
    const second: @import("../4_semantics/global/graph.zig").GlobalFunctionId = for (graph.functions.items, 0..) |function, raw| {
        if (std.mem.eql(u8, graph.text(graph.declaration(function.declaration).name), "second")) break @enumFromInt(raw);
    } else return error.MissingSecond;
    var previous = try session.prepareContinuation(&.{module}, &diagnostics, first);
    defer previous.deinit();
    const checked = previous.checked.?;
    const first_body = checked.graph.function(first).body;
    try std.testing.expect(checked.unit.?.contains(first));
    try std.testing.expect(!checked.unit.?.contains(second));
    try session.accept(&previous);
    var current = try session.prepareContinuation(&.{module}, &diagnostics, second);
    defer current.deinit();
    try std.testing.expect(current.checked.?.unit.?.contains(second));
    try std.testing.expect(!current.checked.?.unit.?.contains(first));
    try std.testing.expectEqual(first_body, current.checked.?.graph.function(first).body);
    try std.testing.expect(current.checked.?.graph.function(first).body != null);
    try std.testing.expect(current.checked.?.graph == &session.semantic.relocation.graph);
    try std.testing.expect(!diagnostics.hasErrors());
}

test "semantic storage domain metadata is released with its graph owner" {
    const a = std.testing.allocator;
    var diagnostics = try diagnostics_mod.Diagnostics.init(&a, &.{});
    defer diagnostics.deinit();
    var module = try sourceModule(a,
        \\Readable#(.Source: Type): Contract = (
        \\    .contents: Region#(Source)
        \\    .read: (.source: &Source) -> (.result: Int32) where {}
        \\)
        \\Box := (.value: Int32)
        \\implement Readable#(Box) (
        \\    .contents = region(self.value),
        \\
        \\    .read = (.source: &Box) -> (.result: Int32) { result = source&.value }
        \\)
        \\main := () -> (.status_code: Int32 = 0) {
        \\    box :: Box = (.value = 42)
        \\    erased ::= Virtual#(.contract: Readable)(.value = &box)
        \\    status_code = Readable#().read(&erased).result
        \\}
    , &diagnostics);
    defer module.deinit(a);
    var session: sema.Session = undefined;
    try session.init(a, &.{module}, .{ .diagnostics = &diagnostics, .exhaustive_function_bodies = false });
    defer session.deinit();
    try session.advance();
    var checked = try session.finish();
    defer checked.deinit(a);
    try std.testing.expect(checked.graph.virtualizes.items.len != 0);
    const mapping = checked.graph.virtualizes.items[0].domains;
    try std.testing.expectEqual(@as(usize, 1), mapping.len);
    try std.testing.expectEqual(@as(u32, 0), mapping[0].paths[0].fields[0]);
    try std.testing.expect(!diagnostics.hasErrors());
}

fn rejectEvaluatedCandidate(allocator: std.mem.Allocator) !void {
    const a = std.testing.allocator;
    var diagnostic_arena = std.heap.ArenaAllocator.init(a);
    defer diagnostic_arena.deinit();
    const diagnostic_allocator = diagnostic_arena.allocator();
    var diagnostics = try diagnostics_mod.Diagnostics.init(&diagnostic_allocator, &.{});
    defer diagnostics.deinit();
    var module = try sourceModule(a,
        \\answer := () -> (.result: Int32) {
        \\    frozen ::= #run () -> (.value: (.answer: Int32)) { value = (.answer = 42) }
        \\    result = frozen.answer
        \\}
    , &diagnostics);
    defer module.deinit(a);
    var session = try CompilationSession.init(allocator, &.{}, .{});
    defer session.deinit();
    const graph = &session.semantic.relocation.graph;
    const saved = graph.checkpoint();
    {
        var rejected = try session.prepare(&.{module}, &diagnostics);
        defer rejected.deinit();
        try std.testing.expect(rejected.checked.?.graph == graph);
        try std.testing.expect(graph.comptime_requests.items.len != 0);
        for (graph.comptime_requests.items) |request|
            try std.testing.expect(graph.node(request).content == .struct_value_literal);
    }
    try std.testing.expectEqualDeep(saved, graph.checkpoint());
    var accepted = try session.prepare(&.{module}, &diagnostics);
    defer accepted.deinit();
    try session.accept(&accepted);
    try std.testing.expectEqual(@as(usize, 0), graph.comptime_requests.items.len);
    try std.testing.expectEqual(@as(u64, 1), session.revision);
    try std.testing.expect(!diagnostics.hasErrors());
}

test "compilation session rolls back evaluated aggregate requests and allocation failures" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, rejectEvaluatedCandidate, .{});
}
