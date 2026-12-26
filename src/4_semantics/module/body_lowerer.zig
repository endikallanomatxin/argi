const std = @import("std");
const entry_interface = @import("../entry_interface.zig");
const diagnostics_mod = @import("../../1_base/diagnostic.zig");
const literals = @import("../semantic_literals.zig");
const tok = @import("../../2_tokens/token.zig");
const syn = @import("../../3_syntax/syntax_tree.zig");
const graph_mod = @import("graph.zig");
const entities = @import("entities.zig");
const primitives = @import("../primitives/schema.zig");
const views = @import("views.zig");
const writer_mod = @import("writer.zig");
const type_lowerer = @import("type_lowerer.zig");

pub const Stats = struct { lowered_functions: u32 = 0 };

const NamedBinding = struct {
    name: primitives.StringRange,
    id: entities.ModuleBindingId,
    ty: ?entities.ModuleTypeId,
    assumed: bool = false,
};
const RefinedValue = struct {
    name: primitives.StringRange,
    node: entities.ModuleNodeId,
    ty: ?entities.ModuleTypeId,
    assumed: bool = false,
};
const ScopeMark = struct {
    bindings: usize,
    refinements: usize,
    module_aliases: usize,
};
pub const Lowered = struct { node: entities.ModuleNodeId, ty: ?entities.ModuleTypeId };
const ExpressionMode = enum { body, initializer };

pub fn lowerSourceFunctions(
    allocator: std.mem.Allocator,
    graph: *graph_mod.ModuleSemanticGraph,
    files: []const graph_mod.FileInput,
    diagnostics: ?*diagnostics_mod.Diagnostics,
) !Stats {
    var context = Context{
        .allocator = allocator,
        .graph = graph,
        .files = files,
        .diagnostics = diagnostics,
        .writer = writer_mod.Writer.init(allocator, graph),
        .bindings = std.array_list.Managed(NamedBinding).init(allocator),
        .refinements = std.array_list.Managed(RefinedValue).init(allocator),
        .module_aliases = std.array_list.Managed(type_lowerer.LexicalModuleAlias).init(allocator),
        .scope_marks = std.array_list.Managed(ScopeMark).init(allocator),
    };
    defer context.bindings.deinit();
    defer context.refinements.deinit();
    defer context.module_aliases.deinit();
    defer context.scope_marks.deinit();
    return context.lowerFunctions();
}

pub fn lowerInitializerExpression(
    allocator: std.mem.Allocator,
    graph: *graph_mod.ModuleSemanticGraph,
    files: []const graph_mod.FileInput,
    file_index: u32,
    node: syn.NodeIndex,
    expected: ?entities.ModuleTypeId,
    diagnostics: ?*diagnostics_mod.Diagnostics,
) !Lowered {
    var context = Context{
        .allocator = allocator,
        .graph = graph,
        .files = files,
        .diagnostics = diagnostics,
        .writer = writer_mod.Writer.init(allocator, graph),
        .bindings = std.array_list.Managed(NamedBinding).init(allocator),
        .refinements = std.array_list.Managed(RefinedValue).init(allocator),
        .module_aliases = std.array_list.Managed(type_lowerer.LexicalModuleAlias).init(allocator),
        .scope_marks = std.array_list.Managed(ScopeMark).init(allocator),
        .expression_mode = .initializer,
    };
    defer context.bindings.deinit();
    defer context.refinements.deinit();
    defer context.module_aliases.deinit();
    defer context.scope_marks.deinit();
    context.file_index = file_index;
    const file = files[@intCast(file_index)];
    context.tree = file.tree;
    context.source = file.source;
    try context.seedGlobalBindings();
    try context.seedGlobalModuleAliases();
    return context.lowerNode(node, expected);
}

const PipeOperandOverride = struct { syntax: syn.NodeIndex, value: Lowered };

const Context = struct {
    allocator: std.mem.Allocator,
    graph: *graph_mod.ModuleSemanticGraph,
    files: []const graph_mod.FileInput,
    in_defer: bool = false,
    defer_loop_depth: u32 = 0,
    diagnostics: ?*diagnostics_mod.Diagnostics,
    writer: writer_mod.Writer,
    bindings: std.array_list.Managed(NamedBinding),
    refinements: std.array_list.Managed(RefinedValue),
    module_aliases: std.array_list.Managed(type_lowerer.LexicalModuleAlias),
    scope_marks: std.array_list.Managed(ScopeMark),
    file_index: u32 = 0,
    tree: *const syn.FileSyntaxTree = undefined,
    source: []const u8 = &.{},
    pipe_value: ?Lowered = null,
    pipe_operand_overrides: []const PipeOperandOverride = &.{},
    expression_mode: ExpressionMode = .body,
    suppress_implicit_copies: bool = false,
    current_function: ?entities.ModuleFunctionId = null,
    temporary_declarations: ?*std.array_list.Managed(entities.ModuleNodeId) = null,
    entry_parent: ?*Context = null,
    generated_source: ?primitives.SourceRef = null,
    entry_captures: std.ArrayList(struct { name: primitives.StringRange, ty: entities.ModuleTypeId, value: entities.ModuleNodeId, local: entities.ModuleBindingId }) = .empty,

    fn lowerFunctions(self: *Context) !Stats {
        var stats: Stats = .{};
        var raw_index: usize = 0;
        // Source interfaces are complete before this pass. Generated entry
        // helpers are emitted with their bodies and need no second lowering.
        // Fetch by ID: lowering a source body can relocate the function pool.
        const source_function_count = self.graph.functions.items.len;
        const source_declaration_count = self.graph.declarations.items.len - self.graph.generated_declaration_count;
        while (raw_index < source_function_count) : (raw_index += 1) {
            const interface = self.graph.functions.items[raw_index];
            const function_id: entities.ModuleFunctionId = @enumFromInt(@as(u32, @intCast(raw_index)));
            if (@intFromEnum(interface.declaration) >= source_declaration_count) continue;
            self.current_function = function_id;
            // Function interfaces participate in dispatch even when their
            // bodies are unreachable, so their pending work is global.
            self.writer.pending_owner_function = null;
            const source_decl = self.graph.declarations.items[@intFromEnum(interface.declaration)];
            self.file_index = source_decl.module_file_index;
            const file = self.files[@intCast(self.file_index)];
            self.tree = file.tree;
            self.source = file.source;
            const declaration_node = graph_mod.declarationSyntaxNode(self.files, source_decl) orelse continue;
            const declaration = switch (source_decl.kind) {
                .function, .type => self.tree.functionDeclaration(declaration_node) orelse continue,
                .test_function => (self.tree.testDeclaration(declaration_node) orelse continue).function,
                else => continue,
            };
            if (declaration.generic_params.len != 0 or declaration.generic_params_struct != null) continue;
            if (declaration.c_abi and declaration.body == null) {
                for (0..interface.input.len) |offset| {
                    const field = try views.fieldView(self.graph, @enumFromInt(interface.input.start + @as(u32, @intCast(offset))));
                    if (std.mem.eql(u8, self.graph.text(field.name), "ffi"))
                        return self.foreignOptionError(declaration_node, "CFunction imports reserve '.ffi' for the checked capability; rename the C parameter");
                }
            }

            self.bindings.clearRetainingCapacity();
            self.refinements.clearRetainingCapacity();
            self.module_aliases.clearRetainingCapacity();
            self.scope_marks.clearRetainingCapacity();
            try self.seedGlobalModuleAliases();
            try self.pushScope();
            var inputs = std.array_list.Managed(entities.ModuleBindingId).init(self.allocator);
            defer inputs.deinit();
            var outputs = std.array_list.Managed(entities.ModuleBindingId).init(self.allocator);
            defer outputs.deinit();
            const deferred_signature = views.functionSignatureDeferred(self.graph, function_id);
            const staged_body = deferred_signature or (if (declaration.body) |body| self.tree.hasComptimeSelection(body) else false);
            if (!deferred_signature) {
                try self.bindInterface(interface.input, .constant, &inputs);
                try self.bindInterface(interface.output, .variable, &outputs);
            }
            const input_range = try self.writer.appendBindingRefs(inputs.items);
            const output_range = try self.writer.appendBindingRefs(outputs.items);
            self.writer.pending_owner_function = function_id;
            const body = if (staged_body) null else if (declaration.body) |body_node|
                try self.lowerBlockWithDefaults(body_node, .{ .syntax = declaration.output, .bindings = outputs.items, .fields = interface.output })
            else
                null;
            const isolated = if (declaration.c_function_pointer) if (declaration.c_options) |options| try self.lowerCallbackOptions(options) else false else false;
            const foreign = if (!declaration.c_function_pointer and declaration.c_options != null) try self.lowerForeignOptions(declaration.c_options.?) else ForeignOptions{};
            if (foreign.exported and declaration.body == null)
                return self.foreignOptionError(declaration.c_options.?, "an exported CFunction requires a body");
            const inferred_error_reasons = try self.interfaceUsesInferredErrable(interface.output);
            const declared_access = try @import("parameterized/lowerer.zig").lowerNativeAccess(self.allocator, self.graph, self.files, self.file_index, declaration, self.diagnostics);
            const previous = self.graph.functions.items[@intFromEnum(function_id)];
            self.graph.functions.items[@intFromEnum(function_id)] = .{
                .declaration = previous.declaration,
                .input = previous.input,
                .output = previous.output,
                .input_type = previous.input_type,
                .output_type = previous.output_type,
                .body = body,
                .foreign_symbol = foreign.symbol,
                .declared_access = declared_access.bounds,
                .input_bindings = input_range,
                .output_bindings = output_range,
                .flags = .{
                    .is_entry = self.files[self.file_index].is_entry and !declaration.c_function_pointer,
                    .is_once = declaration.is_once,
                    .is_test = source_decl.kind == .test_function,
                    .has_declared_body = declaration.body != null,
                    .is_c_abi = declaration.c_abi,
                    .is_c_function_pointer = declaration.c_function_pointer,
                    .is_isolated_callback = isolated,
                    .is_audited_isolated_import = declared_access.isolated_import,
                    .is_c_export = foreign.exported,
                    .uses_inferred_error_reasons = inferred_error_reasons,
                },
            };
            self.popScope();
            stats.lowered_functions += 1;
        }
        self.writer.pending_owner_function = null;
        return stats;
    }

    // Options become owned module-local metadata. Cached canonical graphs and
    // global relocation must not recover foreign names from borrowed syntax.
    fn lowerCallbackOptions(self: *Context, options: syn.NodeIndex) !bool {
        const fields = self.tree.structValueLiteral(options).?.fields;
        var isolated: ?bool = null;
        for (fields) |field| {
            if (self.tree.tag(field) != .struct_value_field or !std.mem.eql(u8, self.tree.tokenTextFromSource(self.source, self.tree.mainToken(field)), "isolated"))
                return self.foreignOptionError(field, "CFunctionPointer supports only the '.isolated' option");
            if (isolated != null) return self.foreignOptionError(field, "duplicate CFunctionPointer '.isolated' option");
            const value = self.tree.data(field).node;
            const literal = self.tree.literal(value) orelse return self.foreignOptionError(value, "CFunctionPointer '.isolated' requires a boolean literal");
            const content = self.tree.tokenContent(literal.token);
            if (content != .literal or content.literal != .bool_literal) return self.foreignOptionError(value, "CFunctionPointer '.isolated' requires a boolean literal");
            isolated = content.literal.bool_literal;
        }
        return isolated orelse false;
    }

    const ForeignOptions = struct { symbol: ?primitives.StringRange = null, exported: bool = false };

    fn lowerForeignOptions(self: *Context, options: syn.NodeIndex) !ForeignOptions {
        const fields = self.tree.structValueLiteral(options).?.fields;
        var symbol: ?primitives.StringRange = null;
        var exported: ?bool = null;
        for (fields) |field| {
            if (self.tree.tag(field) != .struct_value_field)
                return self.foreignOptionError(field, "CFunction options must be named");
            const name = self.tree.tokenTextFromSource(self.source, self.tree.mainToken(field));
            if (std.mem.eql(u8, name, "export")) {
                if (exported != null) return self.foreignOptionError(field, "duplicate CFunction '.export' option");
                const value = self.tree.data(field).node;
                const literal = self.tree.literal(value) orelse
                    return self.foreignOptionError(value, "CFunction '.export' requires a boolean literal");
                const content = self.tree.tokenContent(literal.token);
                if (content != .literal or content.literal != .bool_literal)
                    return self.foreignOptionError(value, "CFunction '.export' requires a boolean literal");
                exported = content.literal.bool_literal;
                continue;
            }
            if (!std.mem.eql(u8, name, "symbol"))
                return self.foreignOptionError(field, "unsupported CFunction option; expected '.symbol' or '.export'");
            if (symbol != null) return self.foreignOptionError(field, "duplicate CFunction '.symbol' option");
            const value = self.tree.data(field).node;
            const literal = self.tree.literal(value) orelse
                return self.foreignOptionError(value, "CFunction '.symbol' requires a string literal");
            const content = self.tree.tokenContent(literal.token);
            if (content != .literal or content.literal != .string_literal)
                return self.foreignOptionError(value, "CFunction '.symbol' requires a string literal");
            const raw = self.tree.tokenTextFromSource(self.source, literal.token);
            const decoded = try tok.decodeStringLiteral(self.allocator, raw);
            defer if (std.mem.indexOfScalar(u8, raw, '\\') != null) self.allocator.free(decoded);
            if (decoded.len == 0 or std.mem.indexOfScalar(u8, decoded, 0) != null)
                return self.foreignOptionError(value, "CFunction '.symbol' must be nonempty and contain no NUL bytes");
            symbol = try self.writer.addString(decoded);
        }
        return .{ .symbol = symbol, .exported = exported orelse false };
    }

    fn foreignOptionError(self: *Context, node: syn.NodeIndex, message: []const u8) error{ OutOfMemory, Reported } {
        if (self.diagnostics) |bag| try bag.add(self.tree.tokenLocation(self.tree.mainToken(node)), .semantic, "{s}", .{message});
        return error.Reported;
    }

    fn interfaceUsesInferredErrable(self: *const Context, fields: graph_mod.FieldRange) !bool {
        for (0..fields.len) |offset| {
            const field_id: entities.ModuleFieldId = @enumFromInt(fields.start + @as(u32, @intCast(offset)));
            const field = try views.fieldView(self.graph, field_id);
            switch (try views.typeView(self.graph, field.ty)) {
                .resolved => |ty| switch (ty) {
                    .inferred_errable => return true,
                    else => {},
                },
                .external => {},
            }
        }
        return false;
    }

    fn bindInterface(
        self: *Context,
        range: graph_mod.FieldRange,
        mutability: primitives.Mutability,
        result: *std.array_list.Managed(entities.ModuleBindingId),
    ) !void {
        for (0..range.len) |offset| {
            const field_id: entities.ModuleFieldId = @enumFromInt(range.start + @as(u32, @intCast(offset)));
            const field = try views.fieldView(self.graph, field_id);
            const id = try self.writer.addBinding(.{
                .name = field.name,
                .source = field.source,
                .ty = field.ty,
                .initialization = field.default_value,
                .mutability = mutability,
            });
            try result.append(id);
            try self.bindings.append(.{ .name = field.name, .id = id, .ty = field.ty });
        }
    }

    const OutputDefaults = struct { syntax: syn.NodeIndex, bindings: []const entities.ModuleBindingId, fields: ?graph_mod.FieldRange = null };

    fn lowerBlock(self: *Context, node: syn.NodeIndex) anyerror!entities.ModuleBlockId {
        return self.lowerBlockWithDefaults(node, null);
    }

    fn lowerBlockWithDefaults(self: *Context, node: syn.NodeIndex, defaults: ?OutputDefaults) anyerror!entities.ModuleBlockId {
        // Else-if syntax is a nested statement, but branch semantics use blocks.
        const source_statements = if (self.tree.codeBlock(node)) |block|
            block.statements
        else if (self.tree.ifStatement(node) != null)
            &.{node}
        else
            return error.ExpectedCodeBlock;
        try self.pushScope();
        defer self.popScope();
        var nodes = std.array_list.Managed(entities.ModuleNodeId).init(self.allocator);
        defer nodes.deinit();
        var temporaries = std.array_list.Managed(entities.ModuleNodeId).init(self.allocator);
        defer temporaries.deinit();
        const previous_temporaries = self.temporary_declarations;
        self.temporary_declarations = &temporaries;
        defer self.temporary_declarations = previous_temporaries;
        // Defaults execute in the same lexical scope as the body. In particular,
        // pipe/handle temporaries need ordinary declarations and scope cleanup.
        if (defaults) |entry| {
            if (self.tree.structTypeLiteral(entry.syntax) == null) {
                const fields = entry.fields orelse return error.ExpectedRecordSignature;
                if (fields.len != entry.bindings.len) return error.InterfaceFieldCountMismatch;
                for (self.graph.semantic.fields.items[fields.start..][0..fields.len], entry.bindings) |field, binding| {
                    const initializer = field.default_value orelse continue;
                    const write = try self.resolved(entry.syntax, field.ty, .{ .assignment = .{ .binding = binding, .value = initializer } });
                    try nodes.append(write.node);
                }
            } else {
                const fields = self.tree.structTypeLiteral(entry.syntax).?.fields;
                if (fields.len != entry.bindings.len) return error.InterfaceFieldCountMismatch;
                for (fields, entry.bindings) |field_node, binding| {
                    const field = self.tree.structTypeField(field_node) orelse return error.InvalidStructField;
                    const initializer = field.default_value orelse continue;
                    temporaries.clearRetainingCapacity();
                    const ty = self.graph.semantic.bindings.items[@intFromEnum(binding)].ty;
                    const value = try self.valuePosition(initializer, try self.lowerNode(initializer, ty));
                    try nodes.appendSlice(temporaries.items);
                    const write = try self.resolved(initializer, ty, .{ .assignment = .{ .binding = binding, .value = value.node } });
                    try nodes.append(write.node);
                }
            }
        }
        var ret_val: ?entities.ModuleNodeId = null;
        for (source_statements) |statement| {
            temporaries.clearRetainingCapacity();
            if (self.tree.tag(statement) == .assume_statement) {
                if (self.tree.assumedDeclaration(statement)) |declaration| {
                    const value = try self.lowerNode(declaration, null);
                    try nodes.appendSlice(temporaries.items);
                    try nodes.append(value.node);
                    ret_val = value.node;
                }
                const name = self.tree.tokenTextFromSource(self.source, self.tree.mainToken(statement));
                var binding = self.lookupBinding(name) orelse return error.UnknownAssumedVariable;
                binding.assumed = true;
                try self.bindings.append(binding);
                continue;
            }
            if (try self.lowerLocalModuleAlias(statement)) continue;
            const value = try self.lowerNode(statement, null);
            try nodes.appendSlice(temporaries.items);
            try nodes.append(value.node);
            ret_val = value.node;
        }
        const block = try self.writer.addBlock(.{ .nodes = try self.writer.appendNodeRefs(nodes.items), .ret_val = ret_val });
        var assumptions: std.ArrayList(entities.ModuleBindingId) = .empty;
        defer assumptions.deinit(self.allocator);
        for (self.bindings.items, 0..) |binding, index| {
            if (!binding.assumed) continue;
            var shadowed = false;
            for (self.bindings.items[index + 1 ..]) |later| {
                if (std.mem.eql(u8, self.graph.text(binding.name), self.graph.text(later.name))) {
                    shadowed = true;
                    break;
                }
            }
            if (!shadowed) try assumptions.append(self.allocator, binding.id);
        }
        if (assumptions.items.len != 0) try self.graph.semantic.block_assumptions.append(self.allocator, .{
            .block = block,
            .bindings = try self.writer.appendBindingRefs(assumptions.items),
        });
        return block;
    }

    fn lowerNode(self: *Context, node: syn.NodeIndex, expected: ?entities.ModuleTypeId) anyerror!Lowered {
        // A deferred action must complete without bypassing remaining defers
        // or automatic owner cleanup. Handle its failures locally instead.
        if (self.in_defer) switch (self.tree.tag(node)) {
            .return_statement, .error_propagation, .error_context, .error_report_return, .error_report_return_block => {
                if (self.diagnostics) |bag| try bag.add(self.tree.tokenLocation(self.tree.mainToken(node)), .semantic, "cannot return or propagate errors from a deferred action; use handle to process the error locally", .{});
                return error.Reported;
            },
            .break_statement, .continue_statement => if (self.defer_loop_depth == 0) {
                if (self.diagnostics) |bag| try bag.add(self.tree.tokenLocation(self.tree.mainToken(node)), .semantic, "cannot exit an enclosing loop from a deferred action", .{});
                return error.Reported;
            },
            else => {},
        };

        const previous_loop_depth = self.defer_loop_depth;
        if (self.in_defer and (self.tree.tag(node) == .while_statement or self.tree.forStatement(node) != null)) self.defer_loop_depth += 1;
        defer self.defer_loop_depth = previous_loop_depth;

        for (self.pipe_operand_overrides) |entry| if (entry.syntax == node) return entry.value;
        if (self.expression_mode == .initializer) switch (self.tree.tag(node)) {
            .literal,
            .identifier,
            .function_call,
            .comptime_entry,
            .struct_value_literal,
            .choice_literal,
            .choice_some_literal,
            .list_literal,
            .struct_field_access,
            .index_access,
            .binary_add,
            .binary_subtract,
            .binary_multiply,
            .binary_divide,
            .binary_modulo,
            .compare_equal,
            .compare_not_equal,
            .compare_less,
            .compare_greater,
            .compare_less_equal,
            .compare_greater_equal,
            .logical_and,
            .logical_or,
            .address_of,
            .address_of_mut,
            .address_of_concurrent,
            .dereference,

            .type_name,
            .pointer_type,
            .pointer_type_mut,
            .pointer_type_concurrent,
            .nullable_type,
            .inferred_errable_type,
            .array_type,
            .specialization,
            .associated_type_projection,
            .struct_type_literal,
            .choice_type_literal,
            => {},
            else => {
                if (self.diagnostics) |bag| {
                    try bag.add(self.tree.tokenLocation(self.tree.mainToken(node)), .semantic, "this expression is not supported in an initializer", .{});
                    return error.Reported;
                }
                return error.UnsupportedInitializerExpression;
            },
        };
        return switch (self.tree.tag(node)) {
            .literal => self.lowerLiteral(node),
            .identifier => self.lowerIdentifier(node, expected),
            .pipe_placeholder => self.pipe_value orelse return error.PipePlaceholderOutsidePipe,
            .symbol_declaration_constant, .symbol_declaration_variable => self.lowerBinding(node),
            .assignment => self.lowerAssignment(node, expected),
            .expression_statement => self.lowerNode(self.tree.unaryOperand(node).?, expected),
            .move_expression => self.wrapUnary(node, .move_value, expected),
            .pipe_expression => self.lowerPipe(node, expected),
            .handle_expression, .error_report_return, .error_report_return_block => self.lowerHandle(node, expected),
            .unwrap_or, .unwrap_or_do => self.lowerUnwrap(node, expected),
            .function_call => self.lowerCall(node, expected),
            .comptime_entry => self.lowerComptimeEntry(node),
            .code_block => self.lowerBlockNode(node),
            .list_literal => self.lowerList(node, expected),
            .struct_value_literal => self.lowerStructValue(node, expected),
            .choice_literal, .choice_some_literal => self.lowerChoiceLiteral(node, expected),
            .struct_field_access => self.lowerField(node, expected),
            .choice_payload_access => self.lowerChoicePayload(node, expected),
            .error_propagation => self.lowerErrorPropagation(node, expected),
            .error_context => self.lowerErrorContext(node, expected),
            .nullable_test => self.lowerNullableTest(node),
            .index_access => self.lowerIndex(node, expected, null),
            .return_statement => self.lowerReturn(node),
            .break_statement => self.resolvedVoid(node, .break_statement),
            .continue_statement => self.resolvedVoid(node, .continue_statement),
            .abort_statement => self.resolvedVoid(node, .abort_statement),
            .binary_add, .binary_subtract, .binary_multiply, .binary_divide, .binary_modulo => self.lowerBinary(node, expected),
            .compare_equal, .compare_not_equal, .compare_less, .compare_greater, .compare_less_equal, .compare_greater_equal => self.lowerComparison(node),
            .logical_and, .logical_or => self.lowerLogical(node),
            .if_statement => self.lowerIf(node),
            .for_value, .for_borrow, .for_mut_borrow, .for_move => self.lowerFor(node),
            .while_statement => self.lowerWhile(node),
            .match_statement => self.lowerMatch(node),
            .defer_statement => self.lowerDefer(node),
            .index_assignment => self.lowerIndexAssignment(node, expected),
            .address_of, .address_of_mut, .address_of_concurrent => self.lowerAddress(node, expected),
            .dereference => self.lowerDereference(node, expected),
            .pointer_assignment => self.lowerPointerAssignment(node, expected),
            .specialization => self.lowerEntityApplication(node),
            .type_name, .pointer_type, .pointer_type_mut, .pointer_type_concurrent, .nullable_type, .inferred_errable_type, .array_type, .associated_type_projection, .struct_type_literal, .choice_type_literal => self.lowerTypeLiteral(node),
            .import_statement => self.lowerImport(node, expected),
            else => return error.UnexpectedBodySyntaxNode,
        };
    }

    fn lowerLiteral(self: *Context, node: syn.NodeIndex) !Lowered {
        const literal = self.tree.literal(node).?;
        const value = self.tree.tokenContent(literal.token).literal;
        return switch (value) {
            .decimal_int_literal, .hexadecimal_int_literal, .octal_int_literal, .binary_int_literal => blk: {
                const parsed = try literals.integerWithDiagnostic(self.tree.tokenTextFromSource(self.source, literal.token), literal.negative, self.diagnostics, self.tree.tokenLocation(literal.token));
                break :blk try self.resolved(node, try self.builtin(.Int32), .{ .int_literal = parsed });
            },
            .regular_float_literal, .scientific_float_literal => blk: {
                const parsed = try literals.float(self.tree.tokenTextFromSource(self.source, literal.token), literal.negative);
                break :blk try self.resolved(node, try self.builtin(.Float32), .{ .float_literal = parsed });
            },
            .bool_literal => |item| self.resolved(node, try self.builtin(.Bool), .{ .bool_literal = item }),
            .char_literal => |item| self.resolved(node, null, .{ .char_literal = item }),
            .string_literal => blk: {
                const raw = self.tree.tokenTextFromSource(self.source, literal.token);
                const decoded = try tok.decodeStringLiteral(self.allocator, raw);
                defer if (std.mem.indexOfScalar(u8, raw, '\\') != null)
                    self.allocator.free(decoded);
                const text = try self.writer.addString(decoded);
                break :blk try self.resolved(node, null, .{ .string_literal = text });
            },
        };
    }

    fn lowerIdentifier(self: *Context, node: syn.NodeIndex, expected: ?entities.ModuleTypeId) !Lowered {
        const text = self.tree.tokenTextFromSource(self.source, self.tree.mainToken(node));
        if (self.lookupRefinement(text)) |refined|
            return .{ .node = refined.node, .ty = refined.ty };
        if (self.lookupBinding(text)) |binding|
            return self.resolved(node, binding.ty, .{ .binding_use = binding.id });
        if (try self.captureEntryBinding(text, node)) |binding|
            return self.resolved(node, binding.ty, .{ .binding_use = binding.id });
        return self.pending(node, .{ .resolve_name_use = .{
            .node = self.nextNodeId(),
            .name = try self.writer.addString(text),
            .source = self.sourceRef(node),
        } }, expected);
    }

    fn captureEntryBinding(self: *Context, name: []const u8, node: syn.NodeIndex) anyerror!?NamedBinding {
        const parent = self.entry_parent orelse return null;
        for (self.entry_captures.items) |capture| {
            if (std.mem.eql(u8, self.graph.text(capture.name), name))
                return .{ .name = capture.name, .id = capture.local, .ty = capture.ty };
        }
        // Module declarations keep their ordinary global resolution. Only names
        // belonging to the enclosing lexical context become entry inputs.
        if (parent.lookupBinding(name) == null) {
            for (self.graph.declarations.items) |declaration|
                if (std.mem.eql(u8, self.graph.text(declaration.name), name)) return null;
        }
        const outer = try parent.lowerIdentifier(node, null);
        const stored_name = try self.writer.addString(name);
        const ty = if (outer.ty) |known| known else blk: {
            // Resolve this hole from the outer value, never by named type lookup.
            const external = try self.writer.addExternalRef(.{ .kind = .type, .module_path = null, .name = stored_name, .source = self.sourceRef(node) });
            const destination = try self.writer.addExternalType(external);
            _ = try self.writer.addPendingOperation(.{ .resolve_value_type = .{ .value = outer.node, .destination = destination } });
            break :blk destination;
        };
        const local = try self.writer.addBinding(.{
            .name = stored_name,
            .source = self.sourceRef(node),
            .ty = ty,
            .mutability = .constant,
        });
        try self.entry_captures.append(self.allocator, .{ .name = stored_name, .ty = ty, .value = outer.node, .local = local });
        return .{ .name = stored_name, .id = local, .ty = ty };
    }

    fn lowerBinding(self: *Context, node: syn.NodeIndex) !Lowered {
        const declaration = self.tree.symbolDeclaration(node).?;
        const declared_ty: ?entities.ModuleTypeId = if (declaration.type_node) |type_node|
            try self.lowerType(type_node)
        else
            null;
        const value = if (declaration.value) |value_node|
            try self.valuePosition(value_node, try self.lowerNode(value_node, declared_ty))
        else
            null;
        const semantic_ty: ?entities.ModuleTypeId = declared_ty orelse if (value) |item| item.ty else null;
        const name_text = self.tree.tokenTextFromSource(self.source, declaration.name_token);
        const name_range = try self.writer.addString(name_text);
        const source = self.sourceRef(node);
        const initialization = if (value) |item| item.node else null;
        const mutability = graph_mod.mutabilityFromSyntax(declaration.mutability);
        const binding = if (semantic_ty) |stored_ty|
            try self.writer.addBinding(.{
                .name = name_range,
                .source = source,
                .ty = stored_ty,
                .initialization = initialization,
                .mutability = mutability,
            })
        else
            try self.writer.addUnresolvedBinding(name_range, source, initialization, mutability);
        try self.captureBindingCleanup(node, binding);
        const name = self.graph.semantic.bindings.items[@intFromEnum(binding)].name;
        try self.bindings.append(.{ .name = name, .id = binding, .ty = semantic_ty });
        return self.resolved(node, semantic_ty, .{ .binding_declaration = binding });
    }

    fn lowerAssignment(self: *Context, node: syn.NodeIndex, expected: ?entities.ModuleTypeId) !Lowered {
        const assignment = self.tree.assignment(node).?;
        const name_text = self.tree.tokenTextFromSource(self.source, assignment.name_token);
        if (std.mem.eql(u8, name_text, "_"))
            return self.valuePosition(assignment.value, try self.lowerNode(assignment.value, expected));
        if (self.lookupBinding(name_text)) |binding| {
            const value = try self.valuePosition(assignment.value, try self.lowerNode(assignment.value, binding.ty));
            return self.resolved(node, binding.ty, .{ .assignment = .{ .binding = binding.id, .value = value.node } });
        }
        const value = try self.valuePosition(assignment.value, try self.lowerNode(assignment.value, expected));
        return self.pending(node, .{ .resolve_name_assignment = .{
            .source = self.sourceRef(node),
            .node = self.nextNodeId(),
            .name = try self.writer.addString(name_text),
            .value = value.node,
        } }, expected orelse value.ty);
    }

    fn lowerPipe(self: *Context, node: syn.NodeIndex, expected: ?entities.ModuleTypeId) !Lowered {
        const op = self.tree.binaryOperation(node).?;
        // A terminal borrow supplies the pointee result type to the preceding
        // pipe stage, allowing output-only comptime arguments to be inferred.
        const lhs_expected = if (self.tree.addressOf(op.rhs) != null and self.tree.tag(self.tree.addressOf(op.rhs).?.value) == .pipe_placeholder)
            if (expected) |ty| try self.pointerChild(ty) else null
        else
            null;
        var evaluations = std.array_list.Managed(entities.ModuleNodeId).init(self.allocator);
        defer evaluations.deinit();
        const lhs = try self.lowerPipeOperand(op.lhs, lhs_expected, &evaluations);
        const previous = self.pipe_value;
        self.pipe_value = lhs;
        defer self.pipe_value = previous;
        const rhs = try self.lowerNode(op.rhs, expected);
        if (evaluations.items.len == 0) return rhs;
        try evaluations.append(rhs.node);
        const block = try self.writer.addBlock(.{ .nodes = try self.writer.appendNodeRefs(evaluations.items), .ret_val = rhs.node });
        return self.resolved(node, rhs.ty, .{ .value_sequence = block });
    }

    // Stable lvalues retain their original storage. Effectful bases and index
    // expressions are cached before projection, so repeated placeholders do
    // not repeat calls and mutable borrows still refer to the original object.
    fn lowerPipeOperand(self: *Context, node: syn.NodeIndex, expected: ?entities.ModuleTypeId, evaluations: *std.array_list.Managed(entities.ModuleNodeId)) anyerror!Lowered {
        switch (self.tree.tag(node)) {
            .identifier, .pipe_placeholder => return self.lowerNode(node, expected),
            .struct_field_access, .choice_payload_access, .dereference, .index_access => {
                const base_node = switch (self.tree.tag(node)) {
                    .struct_field_access => self.tree.structFieldAccess(node).?.value,
                    .choice_payload_access => self.tree.choicePayloadAccess(node).?.value,
                    .dereference => self.tree.unaryOperand(node).?,
                    .index_access => self.tree.binaryOperation(node).?.lhs,
                    else => unreachable,
                };
                const base = try self.lowerPipeOperand(base_node, null, evaluations);
                var entries: [2]PipeOperandOverride = undefined;
                entries[0] = .{ .syntax = base_node, .value = base };
                var count: usize = 1;
                if (self.tree.tag(node) == .index_access) {
                    const index_node = self.tree.binaryOperation(node).?.rhs;
                    const index = try self.cachePipeValue(index_node, try self.lowerNode(index_node, try self.builtin(.UIntNative)), evaluations);
                    entries[1] = .{ .syntax = index_node, .value = index };
                    count = 2;
                }
                const previous = self.pipe_operand_overrides;
                self.pipe_operand_overrides = entries[0..count];
                defer self.pipe_operand_overrides = previous;
                return self.lowerNode(node, expected);
            },
            else => return self.cachePipeValue(node, try self.lowerNode(node, expected), evaluations),
        }
    }

    fn cachePipeValue(self: *Context, node: syn.NodeIndex, value: Lowered, evaluations: *std.array_list.Managed(entities.ModuleNodeId)) !Lowered {
        // Keep literals contextual: hiding them behind a binding would freeze
        // their default width before a call or array index provides its type.
        if (self.tree.tag(node) == .literal) return value;
        const temporaries = self.temporary_declarations orelse return value;
        // Reserve storage in the enclosing lexical block. Initialization stays
        // inside this expression, preserving branches and short-circuiting.
        const name = try self.writer.addString("#pipe_temporary");
        const storage = if (value.ty) |ty|
            try self.writer.addBinding(.{ .name = name, .source = self.sourceRef(node), .ty = ty, .initialization = value.node, .deferred_initialization = true, .mutability = .variable })
        else blk: {
            const id = try self.writer.addUnresolvedBinding(name, self.sourceRef(node), value.node, .variable);
            self.graph.semantic.bindings.items[@intFromEnum(id)].deferred_initialization = true;
            break :blk id;
        };
        try self.captureBindingCleanup(node, storage);
        const declaration = try self.resolved(node, value.ty, .{ .binding_declaration = storage });
        try temporaries.append(declaration.node);
        const assignment = try self.resolved(node, value.ty, .{ .assignment = .{ .binding = storage, .value = value.node } });
        try evaluations.append(assignment.node);
        return self.resolved(node, value.ty, .{ .binding_use = storage });
    }

    // The result storage belongs to the enclosing scope; only its assignment
    // is conditional. Match payloads remain branch-local and are moved into
    // that storage, so cleanup and definite initialization use ordinary flow.
    fn lowerHandle(self: *Context, node: syn.NodeIndex, expected: ?entities.ModuleTypeId) !Lowered {
        const reporting = self.tree.tag(node) == .error_report_return or self.tree.tag(node) == .error_report_return_block;
        const handle = if (reporting) syn.HandleExtra{ .value = self.tree.unaryOperand(node).?, .result_name = .none, .error_name = self.tree.mainToken(node), .body = node } else self.tree.extraData(syn.HandleExtra, self.tree.data(node).extra);
        const value = try self.lowerNode(handle.value, null);
        const payload = try self.pending(node, .{ .resolve_choice_payload = .{
            .requires_errable = true,
            .node = self.nextNodeId(),
            .value = value.node,
            .option_name = try self.writer.addString("ok"),
            .source = self.sourceRef(node),
        } }, expected);
        if (!reporting and handle.result_name == .none) {
            if (expected) |ty| if (ty != try self.builtin(.Void)) {
                if (self.diagnostics) |bag| try bag.add(self.tree.tokenLocation(handle.error_name), .semantic, "handle without a value binding produces Void", .{});
                return error.Reported;
            };
            return self.lowerHandleWithoutResult(node, value.node);
        }
        const result_name = if (reporting) "#reported_value" else self.tree.tokenTextFromSource(self.source, handle.result_name.unwrap().?);
        const error_name = if (reporting) "#reported_error" else self.tree.tokenTextFromSource(self.source, handle.error_name);
        if (std.mem.eql(u8, result_name, error_name)) {
            if (self.diagnostics) |bag| try bag.add(self.tree.tokenLocation(handle.error_name), .semantic, "handle result and error bindings must have different names", .{});
            return error.Reported;
        }
        const result = try self.writer.addUnresolvedBinding(try self.writer.addString(result_name), self.sourceRef(node), payload.node, .variable);
        self.graph.semantic.bindings.items[@intFromEnum(result)].deferred_initialization = true;
        try self.captureBindingCleanup(node, result);
        const declaration = try self.resolved(node, expected, .{ .binding_declaration = result });
        const temporaries = self.temporary_declarations orelse return error.HandleOutsideFunction;
        try temporaries.append(declaration.node);
        const success = try self.writer.addUnresolvedBinding(try self.writer.addString("#handle_success"), self.sourceRef(node), null, .constant);
        const failure = try self.writer.addUnresolvedBinding(try self.writer.addString(error_name), self.sourceRef(node), null, .constant);
        const success_use = try self.resolved(node, expected, .{ .binding_use = success });
        const moved = try self.resolved(node, expected, .{ .move_value = success_use.node });
        const assignment = try self.resolved(node, expected, .{ .assignment = .{ .binding = result, .value = moved.node } });
        const success_body = try self.writer.addBlock(.{ .nodes = try self.writer.appendNodeRefs(&.{assignment.node}), .ret_val = null });
        try self.pushScope();
        try self.bindings.append(.{ .name = self.graph.semantic.bindings.items[@intFromEnum(result)].name, .id = result, .ty = expected });
        try self.bindings.append(.{ .name = self.graph.semantic.bindings.items[@intFromEnum(failure)].name, .id = failure, .ty = null });
        const failure_body = if (reporting) try self.lowerReportReturnBlock(node, failure) else try self.lowerBlock(handle.body);
        self.popScope();
        var cases: [2]entities.ModuleNodeId = undefined;
        for ([_][]const u8{ "ok", "error" }, [_]entities.ModuleBindingId{ success, failure }, [_]entities.ModuleBlockId{ success_body, failure_body }, 0..) |name, binding, body, i| {
            const option = try self.writer.addExternalRef(.{ .kind = .choice_option, .module_path = null, .name = try self.writer.addString(name), .source = self.sourceRef(node) });
            cases[i] = (try self.pending(node, .{ .resolve_match_case = .{ .node = self.nextNodeId(), .option = option, .payload_binding = binding, .body = body, .mode = .move } }, null)).node;
        }
        const dispatch = try self.pending(node, .{ .resolve_match = .{ .node = self.nextNodeId(), .value = value.node, .cases = try self.writer.appendNodeRefs(&cases) } }, try self.builtin(.Void));
        const result_use = try self.resolved(node, expected, .{ .binding_use = result });
        const result_move = try self.resolved(node, expected, .{ .move_value = result_use.node });
        const block = try self.writer.addBlock(.{ .nodes = try self.writer.appendNodeRefs(&.{ dispatch.node, result_move.node }), .ret_val = result_move.node });
        return self.resolved(node, expected, .{ .value_sequence = block });
    }

    // Reporting is an ordinary call. A bare return then follows the
    // enclosing function's output and cleanup rules.
    fn lowerReportReturnBlock(self: *Context, node: syn.NodeIndex, failure: entities.ModuleBindingId) !entities.ModuleBlockId {
        const error_use = try self.resolved(node, null, .{ .binding_use = failure });
        const borrowed = try self.pending(node, .{ .resolve_address = .{
            .node = self.nextNodeId(),
            .value = error_use.node,
            .mutability = .read_only,
        } }, null);
        const start: u32 = @intCast(self.graph.semantic.value_fields.items.len);
        try self.graph.semantic.value_fields.append(self.allocator, .{ .name = try self.writer.addString("err"), .value = borrowed.node });
        const input = try self.resolved(node, null, .{ .struct_value_literal = .{ .fields = .{ .start = start, .len = 1 } } });
        try self.captureAssumedFields(node, input.node);
        const callee = try self.writer.addExternalRef(.{ .kind = .function, .module_path = null, .name = try self.writer.addString("report_error"), .source = self.sourceRef(node) });
        const report = try self.pending(node, .{ .resolve_call = .{ .node = self.nextNodeId(), .callee = callee, .callee_value = null, .input = input.node, .expected_type = null, .visible_bindings = try self.captureVisibleBindings(), .owner_function = self.current_function } }, null);
        const ret = try self.resolved(node, try self.builtin(.Void), .{ .return_statement = .{ .expression = null, .cleanup = .{ .start = 0, .len = 0 } } });
        if (self.tree.tag(node) == .error_report_return_block) {
            const action = try self.lowerBlock(self.tree.data(node).node_and_node.second);
            const action_node = try self.resolved(node, try self.builtin(.Void), .{ .code_block = action });
            return self.writer.addBlock(.{ .nodes = try self.writer.appendNodeRefs(&.{ report.node, action_node.node, ret.node }), .ret_val = null });
        }
        return self.writer.addBlock(.{ .nodes = try self.writer.appendNodeRefs(&.{ report.node, ret.node }), .ret_val = null });
    }

    fn lowerHandleWithoutResult(self: *Context, node: syn.NodeIndex, value: entities.ModuleNodeId) !Lowered {
        const handle = self.tree.extraData(syn.HandleExtra, self.tree.data(node).extra);
        const error_name = self.tree.tokenTextFromSource(self.source, handle.error_name);
        const success = try self.writer.addUnresolvedBinding(try self.writer.addString("#handle_success"), self.sourceRef(node), null, .constant);
        const failure = try self.writer.addUnresolvedBinding(try self.writer.addString(error_name), self.sourceRef(node), null, .constant);
        const success_body = try self.writer.addBlock(.{ .nodes = try self.writer.appendNodeRefs(&.{}), .ret_val = null });
        try self.pushScope();
        try self.bindings.append(.{ .name = self.graph.semantic.bindings.items[@intFromEnum(failure)].name, .id = failure, .ty = null });
        const failure_body = try self.lowerBlock(handle.body);
        self.popScope();
        var cases: [2]entities.ModuleNodeId = undefined;
        for ([_][]const u8{ "ok", "error" }, [_]entities.ModuleBindingId{ success, failure }, [_]entities.ModuleBlockId{ success_body, failure_body }, 0..) |name, binding, body, index| {
            const option = try self.writer.addExternalRef(.{ .kind = .choice_option, .module_path = null, .name = try self.writer.addString(name), .source = self.sourceRef(node) });
            cases[index] = (try self.pending(node, .{ .resolve_match_case = .{ .node = self.nextNodeId(), .option = option, .payload_binding = binding, .body = body, .mode = .move } }, null)).node;
        }
        const dispatch = try self.pending(node, .{ .resolve_match = .{ .node = self.nextNodeId(), .value = value, .cases = try self.writer.appendNodeRefs(&cases) } }, try self.builtin(.Void));
        const block = try self.writer.addBlock(.{ .nodes = try self.writer.appendNodeRefs(&.{dispatch.node}), .ret_val = dispatch.node });
        return self.resolved(node, try self.builtin(.Void), .{ .value_sequence = block });
    }

    fn lowerUnwrap(self: *Context, node: syn.NodeIndex, expected: ?entities.ModuleTypeId) !Lowered {
        const op = self.tree.binaryOperation(node).?;
        const value = try self.lowerNode(op.lhs, null);
        const fallback = try self.lowerNode(op.rhs, expected);
        return self.pending(node, .{ .resolve_nullable_unwrap = .{
            .node = self.nextNodeId(),
            .nullable_value = value.node,
            .fallback_value = fallback.node,
        } }, expected orelse fallback.ty);
    }

    const EntrySignature = struct { fields: graph_mod.FieldRange, ty: ?entities.ModuleTypeId };

    fn entrySignature(self: *Context, syntax: ?syn.NodeIndex) !EntrySignature {
        const node = syntax orelse return .{ .fields = .{ .start = 0, .len = 0 }, .ty = null };
        const literal = self.tree.structTypeLiteral(node) orelse return error.InvalidComptimeEntrySignature;
        var lowerer = self.typeLowerer();
        const type_id = try lowerer.lowerRecordFields(node, literal);
        const ty = try views.typeView(self.graph, type_id);
        if (ty != .resolved) return error.InvalidComptimeEntrySignature;
        const fields = switch (ty.resolved) {
            .nominal => |definition| self.graph.semantic.type_definitions.items[@intFromEnum(definition)].struct_fields orelse return error.InvalidComptimeEntrySignature,
            else => return error.InvalidComptimeEntrySignature,
        };
        return .{ .fields = .{ .start = fields.start, .len = fields.len }, .ty = type_id };
    }

    fn resolveStagedEntryCapture(context: *anyopaque, node: syn.NodeIndex, name: []const u8) anyerror!?@import("parameterized/lowerer.zig").EntryCaptureSource.Value {
        const self: *Context = @ptrCast(@alignCast(context));
        const parent = self.entry_parent orelse return null;
        if (parent.lookupBinding(name)) |binding| {
            const value = try parent.resolved(node, binding.ty, .{ .binding_use = binding.id });
            return .{ .value = value.node };
        }
        for (self.graph.declarations.items) |declaration|
            if (std.mem.eql(u8, self.graph.text(declaration.name), name)) return null;
        return .{ .owner = parent.current_function };
    }

    fn lowerComptimeEntry(self: *Context, node: syn.NodeIndex) anyerror!Lowered {
        const entry = self.tree.comptimeEntry(node).?;
        _ = entry_interface.classifyInput(self.tree, self.source, entry.input, .isolated) catch
            return self.foreignOptionError(node, entry_interface.comptime_input_message);
        const input_signature = try self.entrySignature(entry.input);
        const output_signature = try self.entrySignature(entry.output);
        const input = input_signature.fields;
        const output = output_signature.fields;
        const declaration_id: entities.ModuleDeclId = @enumFromInt(self.graph.declarations.items.len);
        const function_id: entities.ModuleFunctionId = @enumFromInt(self.graph.functions.items.len);
        const generated_name = try std.fmt.allocPrint(self.allocator, "_comptime_entry_{d}_{d}", .{ self.file_index, self.sourceRef(node).offset });
        defer self.allocator.free(generated_name);
        const name = try self.writer.addString(generated_name);
        try self.graph.declarations.append(self.allocator, .{
            .kind = .function,
            .name = name,
            .source_offset = self.sourceRef(node).offset,
            .module_file_index = self.file_index,
            .function_id = function_id,
        });
        self.graph.generated_declaration_count += 1;
        try self.graph.functions.append(self.allocator, .{ .declaration = declaration_id, .input = input, .output = output, .input_type = input_signature.ty, .output_type = output_signature.ty });
        // A separate function scope cannot borrow the enclosing runtime frame.
        // Used outer values become ordinary call inputs, checked for constancy
        // by the shared compile-time evaluator before execution.
        var body = Context{
            .allocator = self.allocator,
            .graph = self.graph,
            .files = self.files,
            .diagnostics = self.diagnostics,
            .writer = writer_mod.Writer.init(self.allocator, self.graph),
            .bindings = std.array_list.Managed(NamedBinding).init(self.allocator),
            .refinements = std.array_list.Managed(RefinedValue).init(self.allocator),
            .module_aliases = std.array_list.Managed(type_lowerer.LexicalModuleAlias).init(self.allocator),
            .scope_marks = std.array_list.Managed(ScopeMark).init(self.allocator),
            .file_index = self.file_index,
            .tree = self.tree,
            .source = self.source,
            .current_function = function_id,
            .entry_parent = self,
        };
        defer body.bindings.deinit();
        defer body.entry_captures.deinit(self.allocator);
        defer body.refinements.deinit();
        defer body.module_aliases.deinit();
        defer body.scope_marks.deinit();
        try body.seedGlobalModuleAliases();
        try body.pushScope();
        var entry_inputs = std.array_list.Managed(entities.ModuleBindingId).init(self.allocator);
        defer entry_inputs.deinit();
        try body.bindInterface(input, .constant, &entry_inputs);
        var outputs = std.array_list.Managed(entities.ModuleBindingId).init(self.allocator);
        defer outputs.deinit();
        try body.bindInterface(output, .variable, &outputs);
        const output_bindings = try body.writer.appendBindingRefs(outputs.items);
        body.writer.pending_owner_function = function_id;
        const staged = self.tree.hasEntryComptimeSelection(entry.body);
        if (staged) try @import("parameterized/lowerer.zig").lowerConcreteEntry(self.graph, &self.writer, self.file_index, self.tree, self.source, node, declaration_id, function_id, .{ .context = &body, .resolve = resolveStagedEntryCapture });
        const block = if (staged) null else if (entry.output) |output_syntax|
            try body.lowerBlockWithDefaults(entry.body, .{ .syntax = output_syntax, .bindings = outputs.items })
        else
            try body.lowerBlock(entry.body);
        var captured_bindings = std.array_list.Managed(entities.ModuleBindingId).init(self.allocator);
        defer captured_bindings.deinit();
        const captured_fields_start: u32 = @intCast(self.graph.semantic.fields.items.len);
        const captured_values_start: u32 = @intCast(self.graph.semantic.value_fields.items.len);
        for (0..input.len) |index| {
            const field = try views.fieldView(self.graph, @enumFromInt(input.start + @as(u32, @intCast(index))));
            _ = try self.writer.addField(field);
            try captured_bindings.append(entry_inputs.items[index]);
        }
        for (body.entry_captures.items) |capture| {
            _ = try self.writer.addField(.{ .name = capture.name, .source = self.sourceRef(node), .ty = capture.ty });
            try captured_bindings.append(capture.local);
            try self.graph.semantic.value_fields.append(self.allocator, .{ .name = capture.name, .value = capture.value });
        }
        self.graph.functions.items[@intFromEnum(function_id)].input = .{ .start = captured_fields_start, .len = input.len + @as(u32, @intCast(body.entry_captures.items.len)) };
        if (body.entry_captures.items.len != 0) {
            const captured_input = self.graph.functions.items[@intFromEnum(function_id)].input;
            self.graph.functions.items[@intFromEnum(function_id)].input_type = try self.writer.addResolvedType(.{ .structural = .{ .fields = captured_input } });
        }
        const input_bindings = try self.writer.appendBindingRefs(captured_bindings.items);
        const previous = self.graph.functions.items[@intFromEnum(function_id)];
        self.graph.functions.items[@intFromEnum(function_id)] = .{
            .declaration = previous.declaration,
            .input = previous.input,
            .output = previous.output,
            .input_type = previous.input_type,
            .output_type = previous.output_type,
            .body = block,
            .input_bindings = input_bindings,
            .output_bindings = output_bindings,
            .flags = .{ .has_declared_body = true, .is_comptime_entry = true, .uses_inferred_error_reasons = try body.interfaceUsesInferredErrable(output) },
        };
        const result_type = if (output.len == 0) try self.builtin(.Void) else if (output.len == 1)
            (try views.fieldView(self.graph, @enumFromInt(output.start))).ty
        else
            output_signature.ty.?;
        if (input.len != 0) {
            return self.lowerSystemEntryWrapper(node, function_id, output, result_type, body.entry_captures.items);
        }
        const arguments = try self.resolved(node, null, .{ .struct_value_literal = .{ .fields = .{ .start = captured_values_start, .len = @intCast(body.entry_captures.items.len) } } });
        const result = try self.resolved(node, result_type, .{ .function_call = .{ .callee = function_id, .input = arguments.node } });
        if (staged) _ = try self.writer.addPendingOperation(.{ .resolve_entry_call = .{ .node = result.node, .callee = function_id } });
        // A directly nested entry executes inside the enclosing compile-time
        // invocation. Its captured inputs belong to that VM frame, not to a
        // separately freezable request with no argument environment.
        if (self.entry_parent == null)
            try self.graph.semantic.comptime_requests.append(self.allocator, result.node);
        return result;
    }

    // A System entry is called from an ordinary checked owner scope. Its
    // resources are locals, never external VM inputs or compiler constants.
    fn lowerSystemEntryWrapper(self: *Context, syntax: syn.NodeIndex, callee: entities.ModuleFunctionId, output: graph_mod.FieldRange, result_type: entities.ModuleTypeId, captures: anytype) !Lowered {
        const source = self.sourceRef(syntax);
        const declaration: entities.ModuleDeclId = @enumFromInt(self.graph.declarations.items.len);
        const function: entities.ModuleFunctionId = @enumFromInt(self.graph.functions.items.len);
        const spelling = try std.fmt.allocPrint(self.allocator, "_comptime_host_{d}_{d}", .{ self.file_index, source.offset });
        defer self.allocator.free(spelling);
        const name = try self.writer.addString(spelling);
        try self.graph.declarations.append(self.allocator, .{ .kind = .function, .name = name, .source_offset = source.offset, .module_file_index = self.file_index, .function_id = function });
        self.graph.generated_declaration_count += 1;
        const input_start: u32 = @intCast(self.graph.semantic.fields.items.len);
        for (captures) |capture| _ = try self.writer.addField(.{ .name = capture.name, .source = source, .ty = capture.ty });
        const input: graph_mod.FieldRange = .{ .start = input_start, .len = @intCast(captures.len) };
        const output_type = self.graph.functions.items[@intFromEnum(callee)].output_type;
        const input_type = try self.writer.addResolvedType(.{ .structural = .{ .fields = input } });
        try self.graph.functions.append(self.allocator, .{ .declaration = declaration, .input = input, .output = output, .input_type = input_type, .output_type = output_type });

        const text = entry_interface.bootstrap_source;
        var tree = try entry_interface.parseSystemScope(self.allocator);
        defer tree.deinit(self.allocator);
        var body: Context = .{
            .allocator = self.allocator,
            .graph = self.graph,
            .files = self.files,
            .diagnostics = self.diagnostics,
            .writer = writer_mod.Writer.init(self.allocator, self.graph),
            .bindings = std.array_list.Managed(NamedBinding).init(self.allocator),
            .refinements = std.array_list.Managed(RefinedValue).init(self.allocator),
            .module_aliases = std.array_list.Managed(type_lowerer.LexicalModuleAlias).init(self.allocator),
            .scope_marks = std.array_list.Managed(ScopeMark).init(self.allocator),
            .file_index = self.file_index,
            .tree = &tree,
            .source = text,
            .current_function = function,
            .generated_source = source,
        };
        defer body.bindings.deinit();
        defer body.refinements.deinit();
        defer body.module_aliases.deinit();
        defer body.scope_marks.deinit();
        body.writer.pending_owner_function = function;
        var inputs = std.array_list.Managed(entities.ModuleBindingId).init(self.allocator);
        defer inputs.deinit();
        var outputs = std.array_list.Managed(entities.ModuleBindingId).init(self.allocator);
        defer outputs.deinit();
        try body.bindInterface(input, .constant, &inputs);
        try body.bindInterface(output, .variable, &outputs);
        const block = try body.lowerBlock(tree.functionDeclaration(tree.roots[0]).?.body.?);
        const original = self.graph.semantic.blocks.items[@intFromEnum(block)];
        var nodes = std.array_list.Managed(entities.ModuleNodeId).init(self.allocator);
        defer nodes.deinit();
        try nodes.appendSlice(self.graph.semantic.node_refs.items[original.nodes.start..][0..original.nodes.len]);
        var system: ?entities.ModuleBindingId = null;
        for (nodes.items) |id| {
            const node = self.graph.semantic.nodes.items[@intFromEnum(id)];
            if (node != .resolved or node.resolved.content != .binding_declaration) continue;
            const binding = node.resolved.content.binding_declaration;
            if (std.mem.eql(u8, self.graph.text(self.graph.semantic.bindings.items[@intFromEnum(binding)].name), "system")) system = binding;
        }
        const system_binding = system orelse return error.MissingSystemEntryStorage;
        var values = std.array_list.Managed(entities.ValueField).init(self.allocator);
        defer values.deinit();
        const system_value = try body.resolved(syntax, self.graph.semantic.bindings.items[@intFromEnum(system_binding)].ty, .{ .binding_use = system_binding });
        try values.append(.{ .name = try self.writer.addString("system"), .value = system_value.node });
        for (captures, inputs.items) |capture, binding| {
            const value = try body.resolved(syntax, capture.ty, .{ .binding_use = binding });
            try values.append(.{ .name = capture.name, .value = value.node });
        }
        const value_start: u32 = @intCast(self.graph.semantic.value_fields.items.len);
        try self.graph.semantic.value_fields.appendSlice(self.allocator, values.items);
        const arguments = try body.resolved(syntax, null, .{ .struct_value_literal = .{ .fields = .{ .start = value_start, .len = @intCast(values.items.len) } } });
        const call = try body.resolved(syntax, result_type, .{ .function_call = .{ .callee = callee, .input = arguments.node } });
        _ = try body.writer.addPendingOperation(.{ .resolve_entry_call = .{ .node = call.node, .callee = callee } });
        if (outputs.items.len <= 1) {
            if (outputs.items.len == 1) {
                const write = try body.resolved(syntax, result_type, .{ .assignment = .{ .binding = outputs.items[0], .value = call.node } });
                try nodes.append(write.node);
            } else try nodes.append(call.node);
        } else {
            // Evaluate multi-output bodies once, then project their results.
            const temporary = try body.writer.addBinding(.{ .name = try self.writer.addString("#entry_result"), .source = source, .ty = result_type, .initialization = call.node, .mutability = .constant });
            try nodes.append((try body.resolved(syntax, null, .{ .binding_declaration = temporary })).node);
            const use = try body.resolved(syntax, result_type, .{ .binding_use = temporary });
            for (outputs.items, 0..) |binding, index| {
                const field = try views.fieldView(self.graph, @enumFromInt(output.start + @as(u32, @intCast(index))));
                const value = try body.resolved(syntax, field.ty, .{ .struct_field_access = .{ .value = use.node, .field_name = field.name, .field_index = @intCast(index) } });
                try nodes.append((try body.resolved(syntax, field.ty, .{ .assignment = .{ .binding = binding, .value = value.node } })).node);
            }
        }
        self.graph.semantic.blocks.items[@intFromEnum(block)].nodes = try self.writer.appendNodeRefs(nodes.items);
        self.graph.semantic.blocks.items[@intFromEnum(block)].ret_val = null;
        const previous = self.graph.functions.items[@intFromEnum(function)];
        self.graph.functions.items[@intFromEnum(function)] = .{
            .declaration = previous.declaration,
            .input = previous.input,
            .output = previous.output,
            .input_type = previous.input_type,
            .output_type = previous.output_type,
            .body = block,
            .input_bindings = try self.writer.appendBindingRefs(inputs.items),
            .output_bindings = try self.writer.appendBindingRefs(outputs.items),
            .flags = .{ .has_declared_body = true, .is_comptime_entry = true, .is_comptime_host_entry = true },
        };
        const outer_start: u32 = @intCast(self.graph.semantic.value_fields.items.len);
        for (captures) |capture| try self.graph.semantic.value_fields.append(self.allocator, .{ .name = capture.name, .value = capture.value });
        const outer_arguments = try self.resolved(syntax, null, .{ .struct_value_literal = .{ .fields = .{ .start = outer_start, .len = @intCast(captures.len) } } });
        const result = try self.resolved(syntax, result_type, .{ .function_call = .{ .callee = function, .input = outer_arguments.node } });
        if (self.entry_parent == null) try self.graph.semantic.comptime_requests.append(self.allocator, result.node);
        return result;
    }

    fn lowerCall(self: *Context, node: syn.NodeIndex, expected: ?entities.ModuleTypeId) !Lowered {
        const call = self.tree.functionCall(node).?;
        const name_text = self.tree.tokenTextFromSource(self.source, call.callee_token);
        if (try @import("../target_predicate.zig").evaluate(self.allocator, self.tree, self.source, node, self.graph.target, self.diagnostics)) |matched|
            return self.resolved(node, try self.builtin(.Bool), .{ .bool_literal = matched });
        const previous_suppression = self.suppress_implicit_copies;
        if (std.mem.eql(u8, name_text, "is") or std.mem.eql(u8, name_text, "type_of") or
            std.mem.eql(u8, name_text, "size_of") or std.mem.eql(u8, name_text, "alignment_of"))
            self.suppress_implicit_copies = true;
        defer self.suppress_implicit_copies = previous_suppression;
        var callee_value: ?entities.ModuleNodeId = null;
        if (self.tree.structFieldAccess(call.callee)) |member| {
            const local = if (call.module_qualifier) |qualifier|
                self.lookupBinding(self.tree.tokenTextFromSource(self.source, qualifier)) != null
            else
                true;
            if (local) {
                const receiver = try self.lowerNode(member.value, null);
                const field = try self.pending(node, .{ .resolve_field = .{
                    .node = self.nextNodeId(),
                    .value = receiver.node,
                    .field_name = try self.writer.addString(name_text),
                    .source = .{ .file_index = self.file_index, .offset = self.tree.tokenLocation(call.callee_token).offset },
                } }, null);
                callee_value = field.node;
            }
        } else if (call.module_qualifier == null and call.contract_type == null) if (self.lookupBinding(name_text)) |binding| {
            callee_value = (try self.resolved(node, binding.ty, .{ .binding_use = binding.id })).node;
        };
        const input = try self.lowerNode(call.input, null);
        try self.captureAssumedFields(node, input.node);
        const module_path = if (callee_value != null)
            null
        else if (call.module_qualifier) |token_index|
            try self.modulePathForQualifier(token_index, call.callee_token)
        else
            null;
        const external = try self.writer.addExternalRef(.{
            .kind = .function,
            .module_path = module_path,
            .name = try self.writer.addString(name_text),
            .source = self.sourceRef(node),
        });
        const visible_bindings = try self.captureVisibleBindings();
        return self.pending(node, .{ .resolve_call = .{
            .contract_type = if (call.contract_type) |contract| try self.lowerType(contract) else null,
            .node = self.nextNodeId(),
            .callee = external,
            .callee_value = callee_value,
            .input = input.node,
            .expected_type = expected,
            .visible_bindings = visible_bindings,
            .owner_function = self.current_function,
        } }, expected);
    }

    fn captureBindingCleanup(self: *Context, node: syn.NodeIndex, binding: entities.ModuleBindingId) !void {
        for (self.bindings.items) |visible| {
            if (!visible.assumed) continue;
            const input = try self.resolved(node, null, .{ .struct_value_literal = .{ .fields = .{ .start = 0, .len = 0 } } });
            try self.captureAssumedFields(node, input.node);
            self.graph.semantic.bindings.items[@intFromEnum(binding)].cleanup_arguments = input.node;
            break;
        }
    }

    fn captureAssumedFields(self: *Context, source: syn.NodeIndex, input: entities.ModuleNodeId) !void {
        var fields: std.ArrayList(entities.ValueField) = .empty;
        defer fields.deinit(self.allocator);
        for (self.bindings.items, 0..) |binding, index| {
            if (!binding.assumed) continue;
            var shadowed = false;
            for (self.bindings.items[index + 1 ..]) |later| {
                if (std.mem.eql(u8, self.graph.text(binding.name), self.graph.text(later.name))) {
                    shadowed = true;
                    break;
                }
            }
            if (shadowed) continue;
            const use = try self.valuePosition(source, try self.resolved(source, binding.ty, .{ .binding_use = binding.id }));
            try fields.append(self.allocator, .{ .name = binding.name, .value = use.node });
        }
        const start: u32 = @intCast(self.graph.semantic.value_fields.items.len);
        try self.graph.semantic.value_fields.appendSlice(self.allocator, fields.items);
        self.graph.semantic.nodes.items[@intFromEnum(input)].resolved.content.struct_value_literal.assumed_fields = .{
            .start = start,
            .len = @intCast(fields.items.len),
        };
    }

    fn captureVisibleBindings(self: *Context) !entities.BindingRange {
        const refs = &self.graph.semantic.binding_refs;
        const start = std.math.cast(u32, refs.items.len) orelse return error.ModuleSemanticGraphTooLarge;
        const len = std.math.cast(u32, self.bindings.items.len) orelse return error.ModuleSemanticGraphTooLarge;
        try refs.ensureUnusedCapacity(self.allocator, len);
        for (self.bindings.items) |binding| refs.appendAssumeCapacity(binding.id);
        return .{ .start = start, .len = len };
    }

    fn lowerBlockNode(self: *Context, node: syn.NodeIndex) !Lowered {
        const block = try self.lowerBlock(node);
        const body = self.graph.semantic.blocks.items[@intFromEnum(block)];
        const ty: ?entities.ModuleTypeId = if (body.ret_val) |ret_val|
            switch (self.graph.semantic.nodes.items[@intFromEnum(ret_val)]) {
                .resolved => |resolved_node| resolved_node.ty,
                .pending => null,
            }
        else
            try self.builtin(.Void);
        return self.resolved(node, ty, .{ .code_block = block });
    }

    fn lowerList(self: *Context, node: syn.NodeIndex, expected: ?entities.ModuleTypeId) !Lowered {
        const list = self.tree.listLiteral(node).?;
        var nodes = std.array_list.Managed(entities.ModuleNodeId).init(self.allocator);
        defer nodes.deinit();
        for (list.elements) |child| {
            const value = try self.valuePosition(child, try self.lowerNode(child, null));
            try nodes.append(value.node);
        }
        const result = try self.resolved(node, null, .{ .list_literal = .{
            .elements = try self.writer.appendNodeRefs(nodes.items),
        } });
        try self.trackAggregateLiteral(node, result.node, expected);
        return result;
    }

    fn lowerStructValue(self: *Context, node: syn.NodeIndex, expected: ?entities.ModuleTypeId) !Lowered {
        const literal = self.tree.structValueLiteral(node).?;
        var values: std.ArrayList(entities.ValueField) = .empty;
        defer values.deinit(self.allocator);
        for (literal.fields) |field_node| {
            const field = self.tree.valueField(field_node).?;
            const value = try self.valuePosition(field.value, try self.lowerNode(field.value, null));
            const name = if (field.name_token) |token_index|
                try self.writer.addString(self.tree.tokenTextFromSource(self.source, token_index))
            else
                try self.writer.addString("");
            try values.append(self.allocator, .{ .name = name, .value = value.node });
        }
        const start: u32 = @intCast(self.graph.semantic.value_fields.items.len);
        try self.graph.semantic.value_fields.appendSlice(self.allocator, values.items);
        const result = try self.resolved(node, null, .{ .struct_value_literal = .{
            .fields = .{ .start = start, .len = @intCast(literal.fields.len) },
            .dispatch_prefix_positional_count = literal.positional_prefix_count,
        } });
        try self.captureAssumedFields(node, result.node);
        try self.trackAggregateLiteral(node, result.node, expected);
        return result;
    }

    fn captureAggregateAssumptions(self: *Context, source: syn.NodeIndex) !?entities.ModuleNodeId {
        for (self.bindings.items) |binding| if (binding.assumed) {
            const input = try self.resolved(source, null, .{ .struct_value_literal = .{ .fields = .{ .start = 0, .len = 0 } } });
            try self.captureAssumedFields(source, input.node);
            return input.node;
        };
        return null;
    }

    fn trackAggregateLiteral(self: *Context, source: syn.NodeIndex, node: entities.ModuleNodeId, expected: ?entities.ModuleTypeId) !void {
        if (expected) |target| _ = try self.writer.addPendingOperation(.{ .resolve_aggregate_literal = .{
            .node = node,
            .target = .{ .type = target },
            .assumed_arguments = try self.captureAggregateAssumptions(source),
            .owner_function = self.current_function,
        } });
    }

    fn trackAggregateDestination(self: *Context, source: syn.NodeIndex, node: entities.ModuleNodeId, target: @FieldType(@FieldType(entities.PendingOperation, "resolve_aggregate_literal"), "target")) !void {
        const content = self.graph.semantic.nodes.items[@intFromEnum(node)];
        if (content != .resolved) return;
        if (content.resolved.content != .struct_value_literal and content.resolved.content != .list_literal) return;
        _ = try self.writer.addPendingOperation(.{ .resolve_aggregate_literal = .{
            .node = node,
            .target = target,
            .assumed_arguments = try self.captureAggregateAssumptions(source),
            .owner_function = self.current_function,
        } });
    }

    fn lowerChoiceLiteral(self: *Context, node: syn.NodeIndex, expected: ?entities.ModuleTypeId) !Lowered {
        const literal = self.tree.choiceLiteral(node).?;
        const payload = if (literal.payload) |payload_node| (try self.lowerNode(payload_node, null)).node else null;
        const option_text = self.tree.tokenTextFromSource(self.source, literal.name_token);
        const name = try self.writer.addString(option_text);
        const option = try self.writer.addExternalRef(.{
            .kind = .choice_option,
            .module_path = null,
            .name = name,
            .source = self.sourceRef(node),
        });
        return self.pending(node, .{ .resolve_choice_literal = .{
            .node = self.nextNodeId(),
            .option = option,
            .payload = payload,
            .expected_type = expected,
        } }, expected);
    }

    fn lowerField(self: *Context, node: syn.NodeIndex, expected: ?entities.ModuleTypeId) !Lowered {
        const access = self.tree.structFieldAccess(node).?;
        var root = access.value;
        while (self.tree.structFieldAccess(root)) |parent| root = parent.value;
        if (self.tree.tag(root) == .identifier) {
            const root_token = self.tree.mainToken(root);
            const qualifier = self.tree.tokenTextFromSource(self.source, root_token);
            if (self.lookupBinding(qualifier) == null) {
                if (self.moduleAliasPath(qualifier)) |_| {
                    const module_path = try self.modulePathForQualifier(root_token, access.field_token);
                    const is_module = access.value == root or if (self.diagnostics) |diagnostics|
                        try @import("qualified_path.zig").isDiscovered(self.allocator, &diagnostics.source_db, self.graph.module_dir, self.graph.text(module_path))
                    else
                        false;
                    if (is_module) return self.pending(node, .{ .resolve_name_use = .{
                        .node = self.nextNodeId(),
                        .name = try self.writer.addString(self.tree.tokenTextFromSource(self.source, access.field_token)),
                        .module_path = module_path,
                        .source = self.sourceRef(access.value),
                    } }, expected);
                }
            }
        }
        const value = try self.lowerNode(access.value, null);
        return self.pending(node, .{ .resolve_field = .{
            .node = self.nextNodeId(),
            .value = value.node,
            .field_name = try self.writer.addString(self.tree.tokenTextFromSource(self.source, access.field_token)),
            .source = .{ .file_index = self.file_index, .offset = self.tree.tokenLocation(access.field_token).offset },
        } }, expected);
    }

    fn lowerChoicePayload(self: *Context, node: syn.NodeIndex, expected: ?entities.ModuleTypeId) !Lowered {
        const access = self.tree.choicePayloadAccess(node).?;
        const value = try self.lowerNode(access.value, null);
        return self.pending(node, .{ .resolve_choice_payload = .{
            .node = self.nextNodeId(),
            .value = value.node,
            .option_name = try self.writer.addString(self.tree.tokenTextFromSource(self.source, access.variant_token)),
            .source = .{ .file_index = self.file_index, .offset = self.tree.tokenLocation(access.variant_token).offset },
        } }, expected);
    }

    fn lowerErrorPropagation(self: *Context, node: syn.NodeIndex, expected: ?entities.ModuleTypeId) !Lowered {
        const child = try self.lowerNode(self.tree.unaryOperand(node).?, null);
        return self.pending(node, .{ .resolve_error_propagation = .{
            .node = self.nextNodeId(),
            .errable_value = child.node,
            .source = self.sourceRef(node),
            .owner_function = self.current_function,
        } }, expected);
    }

    fn lowerErrorContext(self: *Context, node: syn.NodeIndex, expected: ?entities.ModuleTypeId) !Lowered {
        const op = self.tree.binaryOperation(node).?;
        const value = try self.lowerNode(op.lhs, null);
        const payload = try self.pending(node, .{ .resolve_choice_payload = .{
            .requires_errable = true,
            .node = self.nextNodeId(),
            .value = value.node,
            .option_name = try self.writer.addString("ok"),
            .source = self.sourceRef(node),
        } }, expected);
        const result = try self.writer.addUnresolvedBinding(try self.writer.addString("#context_value"), self.sourceRef(node), payload.node, .variable);
        self.graph.semantic.bindings.items[@intFromEnum(result)].deferred_initialization = true;
        try self.captureBindingCleanup(node, result);
        const declaration = try self.resolved(node, expected, .{ .binding_declaration = result });
        try (self.temporary_declarations orelse return error.ErrorContextOutsideFunction).append(declaration.node);
        const success = try self.writer.addUnresolvedBinding(try self.writer.addString("#context_success"), self.sourceRef(node), null, .constant);
        const failure = try self.writer.addUnresolvedBinding(try self.writer.addString("#context_error"), self.sourceRef(node), null, .constant);
        const success_use = try self.resolved(node, expected, .{ .binding_use = success });
        const moved = try self.resolved(node, expected, .{ .move_value = success_use.node });
        const assignment = try self.resolved(node, expected, .{ .assignment = .{ .binding = result, .value = moved.node } });
        const success_body = try self.writer.addBlock(.{ .nodes = try self.writer.appendNodeRefs(&.{assignment.node}), .ret_val = null });
        const failure_use = try self.resolved(node, null, .{ .binding_use = failure });
        const context = try self.lowerNode(op.rhs, null);
        const start: u32 = @intCast(self.graph.semantic.value_fields.items.len);
        try self.graph.semantic.value_fields.appendSlice(self.allocator, &.{
            .{ .name = try self.writer.addString("error"), .value = failure_use.node },
            .{ .name = try self.writer.addString("context"), .value = context.node },
        });
        const input = try self.resolved(node, null, .{ .struct_value_literal = .{ .fields = .{ .start = start, .len = 2 } } });
        try self.captureAssumedFields(node, input.node);
        const callee = try self.writer.addExternalRef(.{ .kind = .function, .module_path = null, .name = try self.writer.addString("trace_error"), .source = self.sourceRef(node) });
        const call = try self.pending(node, .{ .resolve_call = .{ .node = self.nextNodeId(), .callee = callee, .callee_value = null, .input = input.node, .expected_type = null, .visible_bindings = try self.captureVisibleBindings(), .owner_function = self.current_function } }, null);
        const propagation = try self.pending(node, .{ .resolve_error_propagation = .{
            .node = self.nextNodeId(),
            .errable_value = call.node,
            .source = self.sourceRef(node),
            .owner_function = self.current_function,
        } }, null);
        const unreachable_node = try self.resolved(node, try self.builtin(.Void), .abort_statement);
        const failure_body = try self.writer.addBlock(.{ .nodes = try self.writer.appendNodeRefs(&.{ propagation.node, unreachable_node.node }), .ret_val = null });
        var cases: [2]entities.ModuleNodeId = undefined;
        for ([_][]const u8{ "ok", "error" }, [_]entities.ModuleBindingId{ success, failure }, [_]entities.ModuleBlockId{ success_body, failure_body }, 0..) |name, binding, body, i| {
            const option = try self.writer.addExternalRef(.{ .kind = .choice_option, .module_path = null, .name = try self.writer.addString(name), .source = self.sourceRef(node) });
            cases[i] = (try self.pending(node, .{ .resolve_match_case = .{ .node = self.nextNodeId(), .option = option, .payload_binding = binding, .body = body, .mode = .move } }, null)).node;
        }
        const dispatch = try self.pending(node, .{ .resolve_match = .{ .node = self.nextNodeId(), .value = value.node, .cases = try self.writer.appendNodeRefs(&cases) } }, try self.builtin(.Void));
        const use = try self.resolved(node, expected, .{ .binding_use = result });
        const result_move = try self.resolved(node, expected, .{ .move_value = use.node });
        const block = try self.writer.addBlock(.{ .nodes = try self.writer.appendNodeRefs(&.{ dispatch.node, result_move.node }), .ret_val = result_move.node });
        return self.resolved(node, expected, .{ .value_sequence = block });
    }

    fn lowerNullableTest(self: *Context, node: syn.NodeIndex) !Lowered {
        const value = try self.lowerNode(self.tree.unaryOperand(node).?, null);
        return self.pending(node, .{ .resolve_nullable_test = .{ .node = self.nextNodeId(), .value = value.node } }, try self.builtin(.Bool));
    }

    fn lowerIndex(self: *Context, node: syn.NodeIndex, expected: ?entities.ModuleTypeId, store: ?entities.ModuleNodeId) !Lowered {
        const access = self.tree.indexAccess(node).?;
        const value = try self.lowerNode(access.value, null);
        const index = try self.lowerNode(access.index, null);
        return self.pending(node, .{ .resolve_index = .{
            .node = self.nextNodeId(),
            .value = value.node,
            .index = index.node,
            .store_value = store,
        } }, expected);
    }

    fn lowerIndexAssignment(self: *Context, node: syn.NodeIndex, expected: ?entities.ModuleTypeId) !Lowered {
        const assignment = self.tree.indexAssignment(node).?;
        const target = self.tree.indexAccess(assignment.target) orelse return error.InvalidIndexAssignmentTarget;
        const collection = try self.lowerNode(target.value, null);
        const index = try self.lowerNode(target.index, null);
        const value = try self.lowerNode(assignment.value, expected);
        if (expected == null) try self.trackAggregateDestination(node, value.node, .{ .element = collection.node });
        return self.pending(node, .{ .resolve_index = .{
            .node = self.nextNodeId(),
            .value = collection.node,
            .index = index.node,
            .store_value = value.node,
        } }, expected orelse value.ty);
    }

    fn lowerReturn(self: *Context, node: syn.NodeIndex) !Lowered {
        const ret = self.tree.returnStatement(node).?;
        const expected = try self.currentReturnType();
        const value = if (ret.value) |child|
            try self.valuePosition(child, try self.lowerNode(child, expected))
        else
            null;
        const ty: ?entities.ModuleTypeId = expected orelse if (value) |item| item.ty else try self.builtin(.Void);
        return self.resolved(node, ty, .{ .return_statement = .{
            .expression = if (value) |item| item.node else null,
            .cleanup = .{ .start = @intCast(self.graph.semantic.node_refs.items.len), .len = 0 },
        } });
    }

    fn currentReturnType(self: *Context) !?entities.ModuleTypeId {
        const function_id = self.current_function orelse return null;
        const output = self.graph.functions.items[@intFromEnum(function_id)].output;
        if (output.len != 1) return null;
        const field_id: entities.ModuleFieldId = @enumFromInt(output.start);
        return (try views.fieldView(self.graph, field_id)).ty;
    }

    fn lowerBinary(self: *Context, node: syn.NodeIndex, expected: ?entities.ModuleTypeId) !Lowered {
        const op = self.tree.binaryOperation(node).?;
        const lhs = try self.lowerNode(op.lhs, null);
        const rhs = try self.lowerNode(op.rhs, lhs.ty);
        const operator: primitives.BinaryOperator = switch (self.tree.tag(node)) {
            .binary_add => .addition,
            .binary_subtract => .subtraction,
            .binary_multiply => .multiplication,
            .binary_divide => .division,
            .binary_modulo => .modulo,
            else => unreachable,
        };
        const assumed = try self.resolved(node, null, .{ .struct_value_literal = .{ .fields = .{ .start = 0, .len = 0 } } });
        try self.captureAssumedFields(node, assumed.node);
        const visible_bindings = try self.captureVisibleBindings();
        return self.pending(node, .{ .resolve_binary = .{
            .source = self.sourceRef(node),
            .node = self.nextNodeId(),
            .operator = operator,
            .left = lhs.node,
            .right = rhs.node,
            .visible_bindings = visible_bindings,
            .assumed_arguments = assumed.node,
            .owner_function = self.current_function,
        } }, expected);
    }

    fn lowerComparison(self: *Context, node: syn.NodeIndex) !Lowered {
        const op = self.tree.binaryOperation(node).?;
        const lhs = try self.lowerNode(op.lhs, null);
        const rhs = try self.lowerNode(op.rhs, lhs.ty);
        const operator: primitives.ComparisonOperator = switch (self.tree.tag(node)) {
            .compare_equal => .equal,
            .compare_not_equal => .not_equal,
            .compare_less => .less_than,
            .compare_greater => .greater_than,
            .compare_less_equal => .less_than_or_equal,
            .compare_greater_equal => .greater_than_or_equal,
            else => unreachable,
        };
        const assumed = try self.resolved(node, null, .{ .struct_value_literal = .{ .fields = .{ .start = 0, .len = 0 } } });
        try self.captureAssumedFields(node, assumed.node);
        const visible_bindings = try self.captureVisibleBindings();
        return self.pending(node, .{ .resolve_comparison = .{
            .source = self.sourceRef(node),
            .visible_bindings = visible_bindings,
            .assumed_arguments = assumed.node,
            .owner_function = self.current_function,
            .node = self.nextNodeId(),
            .operator = operator,
            .left = lhs.node,
            .right = rhs.node,
        } }, try self.builtin(.Bool));
    }

    fn lowerLogical(self: *Context, node: syn.NodeIndex) !Lowered {
        const op = self.tree.binaryOperation(node).?;
        const bool_ty = try self.builtin(.Bool);
        const lhs = try self.lowerNode(op.lhs, bool_ty);
        const rhs = try self.lowerNode(op.rhs, bool_ty);
        return self.resolved(node, bool_ty, .{ .logical_operation = .{
            .operator = if (self.tree.tag(node) == .logical_and) .and_ else .or_,
            .left = lhs.node,
            .right = rhs.node,
        } });
    }

    fn lowerIf(self: *Context, node: syn.NodeIndex) !Lowered {
        const statement = self.tree.ifStatement(node).?;
        if (statement.comptime_selection) return error.ConditionalBodyRequiresStagedMaterialization;
        const condition = try self.lowerNode(statement.condition, try self.builtin(.Bool));

        const refinement_len = self.refinements.items.len;
        if (try self.nullableIfRefinement(statement.condition)) |refined|
            try self.refinements.append(refined);
        const then_block = try self.lowerBlock(statement.then_block);
        self.refinements.shrinkRetainingCapacity(refinement_len);

        const else_block = if (statement.else_block) |child| try self.lowerBlock(child) else null;
        return self.resolved(node, try self.builtin(.Void), .{ .if_statement = .{
            .condition = condition.node,
            .then_block = then_block,
            .else_block = else_block,
        } });
    }

    fn nullableIfRefinement(self: *Context, condition: syn.NodeIndex) !?RefinedValue {
        if (self.tree.tag(condition) != .nullable_test) return null;
        const operand = self.tree.unaryOperand(condition) orelse return null;
        if (self.tree.tag(operand) != .identifier) return null;

        const name_text = self.tree.tokenTextFromSource(self.source, self.tree.mainToken(operand));
        const binding = self.lookupBinding(name_text) orelse return null;
        const child_ty = if (binding.ty) |binding_ty| blk: {
            if (self.nullableChild(binding_ty)) |child| break :blk child;
            // An external type can resolve to ?T during GlobalSema. Keep the
            // refinement as pending graph operations until its shape is known.
            const view = views.typeView(self.graph, binding_ty) catch return null;
            if (view == .resolved) return null;
            break :blk null;
        } else null;

        const source_use = try self.resolved(operand, binding.ty, .{ .binding_use = binding.id });
        const some_name = try self.writer.addString("some");
        const payload = try self.pending(condition, .{ .resolve_choice_payload = .{
            .node = self.nextNodeId(),
            .value = source_use.node,
            .option_name = some_name,
            .source = self.sourceRef(condition),
        } }, null);
        const value_name = try self.writer.addString("value");
        const unwrapped = try self.pending(condition, .{ .resolve_field = .{
            .node = self.nextNodeId(),
            .value = payload.node,
            .field_name = value_name,
            .source = self.sourceRef(condition),
        } }, child_ty);

        return .{
            .name = binding.name,
            .node = unwrapped.node,
            .ty = child_ty,
        };
    }

    fn nullableChild(self: *const Context, ty: entities.ModuleTypeId) ?entities.ModuleTypeId {
        const view = views.typeView(self.graph, ty) catch return null;
        return switch (view) {
            .resolved => |resolved_type| switch (resolved_type) {
                .nullable => |child| child,
                else => null,
            },
            .external => null,
        };
    }

    fn lowerWhile(self: *Context, node: syn.NodeIndex) !Lowered {
        const statement = self.tree.whileStatement(node).?;
        const condition = try self.lowerNode(statement.condition, try self.builtin(.Bool));
        const body = try self.lowerBlock(statement.body);
        return self.resolved(node, try self.builtin(.Void), .{ .while_statement = .{ .condition = condition.node, .body = body } });
    }

    fn lowerFor(self: *Context, node: syn.NodeIndex) !Lowered {
        const statement = self.tree.forStatement(node).?;
        const iterable = try self.lowerNode(statement.iterable, null);
        const name_text = self.tree.tokenTextFromSource(self.source, statement.name_token);
        const binding = try self.writer.addUnresolvedBinding(
            try self.writer.addString(name_text),
            self.sourceRef(node),
            null,
            if (statement.mode == .mut_borrow) .variable else .constant,
        );
        try self.pushScope();
        try self.captureBindingCleanup(node, binding);
        const name = self.graph.semantic.bindings.items[@intFromEnum(binding)].name;
        try self.bindings.append(.{ .name = name, .id = binding, .ty = null });
        const body = try self.lowerBlock(statement.body);
        self.popScope();
        return self.pending(node, .{ .resolve_for_each = .{
            .node = self.nextNodeId(),
            .binding = binding,
            .iterable = iterable.node,
            .body = body,
            .mode = graph_mod.forModeFromSyntax(statement.mode),
            .source = self.sourceRef(node),
            .owner_function = self.current_function,
        } }, try self.builtin(.Void));
    }

    fn lowerMatch(self: *Context, node: syn.NodeIndex) !Lowered {
        const statement = self.tree.matchStatement(node).?;
        var value = try self.lowerNode(statement.value, null);
        var evaluations = std.array_list.Managed(entities.ModuleNodeId).init(self.allocator);
        defer evaluations.deinit();
        const borrowed = for (statement.cases) |case_node| {
            const mode = self.tree.matchCase(case_node).?.mode;
            if (mode == .borrow or mode == .mut_borrow) break true;
        } else false;
        // Borrowed payload patterns require stable storage even when the
        // scrutinee is computed. Reserve its owner in the enclosing scope and
        // evaluate it exactly once at the match's lexical position.
        if (borrowed and !self.syntaxIsAddressable(statement.value))
            value = try self.cachePipeValue(statement.value, value, &evaluations);
        var case_nodes = std.array_list.Managed(entities.ModuleNodeId).init(self.allocator);
        defer case_nodes.deinit();
        for (statement.cases) |case_node| {
            const case = self.tree.matchCase(case_node).?;
            const option_name = try self.writer.addString(self.tree.tokenTextFromSource(self.source, case.variant_token));
            const option = try self.writer.addExternalRef(.{
                .kind = .choice_option,
                .module_path = null,
                .name = option_name,
                .source = self.sourceRef(case_node),
            });
            var payload_binding: ?entities.ModuleBindingId = null;
            try self.pushScope();
            if (case.payload_name) |token_index| {
                const text = self.tree.tokenTextFromSource(self.source, token_index);
                const id = try self.writer.addUnresolvedBinding(
                    try self.writer.addString(text),
                    .{ .file_index = self.file_index, .offset = self.tree.tokenLocation(token_index).offset },
                    null,
                    graph_mod.matchCaseModeFromSyntax(case.mode).bindingMutability(),
                );
                try self.captureBindingCleanup(case_node, id);
                payload_binding = id;
                if (!std.mem.eql(u8, text, "_")) {
                    const name = self.graph.semantic.bindings.items[@intFromEnum(id)].name;
                    try self.bindings.append(.{ .name = name, .id = id, .ty = null });
                }
            }
            const body = try self.lowerBlock(case.body);
            self.popScope();
            const case_id = self.nextNodeId();
            const pending_id = try self.writer.addPendingOperation(.{ .resolve_match_case = .{
                .node = case_id,
                .option = option,
                .payload_binding = payload_binding,
                .body = body,
                .mode = graph_mod.matchCaseModeFromSyntax(case.mode),
            } });
            const stored = try self.writer.addNode(.{ .pending = pending_id });
            try case_nodes.append(stored);
        }
        const matched = try self.pending(node, .{ .resolve_match = .{
            .node = self.nextNodeId(),
            .value = value.node,
            .cases = try self.writer.appendNodeRefs(case_nodes.items),
        } }, try self.builtin(.Void));
        if (evaluations.items.len == 0) return matched;
        try evaluations.append(matched.node);
        const block = try self.writer.addBlock(.{ .nodes = try self.writer.appendNodeRefs(evaluations.items), .ret_val = null });
        return self.resolved(node, try self.builtin(.Void), .{ .value_sequence = block });
    }

    fn lowerDefer(self: *Context, node: syn.NodeIndex) !Lowered {
        const previous = self.in_defer;
        self.in_defer = true;
        defer self.in_defer = previous;
        const previous_loop_depth = self.defer_loop_depth;
        self.defer_loop_depth = 0;
        defer self.defer_loop_depth = previous_loop_depth;
        const value = try self.lowerNode(self.tree.unaryOperand(node).?, null);
        return self.pending(node, .{ .resolve_defer = .{ .node = self.nextNodeId(), .value = value.node } }, try self.builtin(.Void));
    }

    fn lowerAddress(self: *Context, node: syn.NodeIndex, expected: ?entities.ModuleTypeId) !Lowered {
        const address = self.tree.addressOf(node).?;
        const pipe_placeholder = self.tree.tag(address.value) == .pipe_placeholder and address.mutability != .concurrent;
        const child_expected = if (expected) |ty| try self.pointerChild(ty) else null;
        const value = try self.lowerNode(address.value, child_expected);
        const mutability = graph_mod.pointerMutabilityFromSyntax(address.mutability);
        if (pipe_placeholder) if (value.ty) |ty| if (try self.pointerChild(ty)) |_| return value;
        const value_addressable = if (pipe_placeholder) switch (self.graph.semantic.nodes.items[@intFromEnum(value.node)]) {
            .resolved => |resolved_value| switch (resolved_value.content) {
                .binding_use, .struct_field_access, .choice_payload_access, .dereference, .array_index => true,
                else => false,
            },
            .pending => |operation| switch (self.graph.semantic.pending_operations.items[@intFromEnum(operation)]) {
                .resolve_name_use, .resolve_field, .resolve_choice_payload, .resolve_index => true,
                else => false,
            },
        } else self.syntaxIsAddressable(address.value);
        if (!value_addressable) {
            if (self.temporary_declarations) |temporaries| {
                // Reserve storage in the enclosing block, but initialize it
                // at this expression so branches and short circuits stay lazy.
                const name = try self.writer.addString("#address_temporary");
                const storage = if (value.ty) |ty|
                    try self.writer.addBinding(.{
                        .name = name,
                        .source = self.sourceRef(address.value),
                        .ty = ty,
                        .initialization = value.node,
                        .deferred_initialization = true,
                        .mutability = .variable,
                    })
                else blk: {
                    const id = try self.writer.addUnresolvedBinding(name, self.sourceRef(address.value), value.node, .variable);
                    self.graph.semantic.bindings.items[@intFromEnum(id)].deferred_initialization = true;
                    break :blk id;
                };
                try self.captureBindingCleanup(address.value, storage);
                const declaration = try self.resolved(address.value, value.ty, .{ .binding_declaration = storage });
                try temporaries.append(declaration.node);
                const assignment = try self.resolved(address.value, value.ty, .{ .assignment = .{ .binding = storage, .value = value.node } });
                return self.pending(node, .{ .resolve_address = .{
                    .node = self.nextNodeId(),
                    .value = assignment.node,
                    .mutability = mutability,
                    .collapse_existing_pointer = pipe_placeholder,
                } }, expected);
            }
        }
        if (value.ty) |child_ty| {
            if (pipe_placeholder) if (try self.pointerChild(child_ty)) |_| return value;
            if (!pipe_placeholder or try views.typeView(self.graph, child_ty) != .external) {
                const ty = try self.writer.addResolvedType(.{ .pointer = .{ .child = child_ty, .mutability = mutability } });
                return self.resolved(node, ty, .{ .address_of = value.node });
            }
        }
        return self.pending(node, .{ .resolve_address = .{
            .node = self.nextNodeId(),
            .value = value.node,
            .mutability = mutability,
            .collapse_existing_pointer = pipe_placeholder,
        } }, null);
    }

    fn syntaxIsAddressable(self: *const Context, node: syn.NodeIndex) bool {
        return switch (self.tree.tag(node)) {
            .identifier, .dereference => true,
            .struct_field_access => self.syntaxIsAddressable(self.tree.structFieldAccess(node).?.value),
            .choice_payload_access => self.syntaxIsAddressable(self.tree.choicePayloadAccess(node).?.value),
            .index_access => self.syntaxIsAddressable(self.tree.indexAccess(node).?.value),
            else => false,
        };
    }

    fn lowerDereference(self: *Context, node: syn.NodeIndex, expected: ?entities.ModuleTypeId) !Lowered {
        const value = try self.lowerNode(self.tree.unaryOperand(node).?, null);
        if (value.ty) |pointer_ty| {
            if (try self.pointerChild(pointer_ty)) |child_ty| {
                return self.resolved(node, child_ty, .{ .dereference = .{
                    .pointer = value.node,
                    .ty = child_ty,
                    .pointer_type = pointer_ty,
                } });
            }
        }
        return self.pending(node, .{ .resolve_dereference = .{
            .node = self.nextNodeId(),
            .pointer = value.node,
        } }, expected);
    }

    fn pointerChild(self: *Context, ty: entities.ModuleTypeId) !?entities.ModuleTypeId {
        return switch (try views.typeView(self.graph, ty)) {
            .external => null,
            .resolved => |semantic_type| switch (semantic_type) {
                .pointer => |pointer| pointer.child,
                else => null,
            },
        };
    }

    fn lowerPointerAssignment(self: *Context, node: syn.NodeIndex, expected: ?entities.ModuleTypeId) !Lowered {
        const assignment = self.tree.pointerAssignment(node).?;
        // Syntax retains the assignment place; the storage operation consumes
        // its address, without loading the old pointee first.
        const pointer_node = if (self.tree.tag(assignment.target) == .dereference)
            self.tree.unaryOperand(assignment.target).?
        else
            assignment.target;
        var pointer = try self.lowerNode(pointer_node, null);
        if (self.tree.tag(assignment.target) != .dereference) {
            pointer = if (pointer.ty) |child| blk: {
                const ty = try self.writer.addResolvedType(.{ .pointer = .{ .child = child, .mutability = .read_write } });
                break :blk try self.resolved(node, ty, .{ .address_of = pointer.node });
            } else try self.pending(node, .{ .resolve_address = .{
                .node = self.nextNodeId(),
                .value = pointer.node,
                .mutability = .read_write,
            } }, null);
        }
        const child_ty = if (pointer.ty) |pointer_ty| try self.pointerChild(pointer_ty) else null;
        const value = try self.lowerNode(assignment.value, child_ty orelse expected);
        if (child_ty == null and expected == null) try self.trackAggregateDestination(node, value.node, .{ .pointee = pointer.node });
        const ty: ?entities.ModuleTypeId = expected orelse value.ty;
        return self.resolved(node, ty, .{ .pointer_assignment = .{ .pointer = pointer.node, .value = value.node } });
    }

    fn lowerEntityApplication(self: *Context, node: syn.NodeIndex) !Lowered {
        const expression = try @import("parameterized/lowerer.zig").lowerConcreteTypeExpression(
            self.graph,
            &self.writer,
            self.file_index,
            self.tree,
            self.source,
            node,
        );
        return self.pending(node, .{ .resolve_entity_value = .{
            .node = self.nextNodeId(),
            .expression = expression,
        } }, null);
    }

    fn lowerTypeLiteral(self: *Context, node: syn.NodeIndex) !Lowered {
        const value = try self.lowerType(node);
        return self.resolved(node, try self.builtin(.Type), .{ .type_literal = value });
    }

    fn wrapUnary(self: *Context, node: syn.NodeIndex, comptime tag: anytype, expected: ?entities.ModuleTypeId) !Lowered {
        const value = try self.lowerNode(self.tree.unaryOperand(node).?, expected);
        return self.resolved(node, value.ty, @unionInit(entities.ResolvedNode.Content, @tagName(tag), value.node));
    }

    fn lowerLocalModuleAlias(self: *Context, node: syn.NodeIndex) !bool {
        const declaration = self.tree.symbolDeclaration(node) orelse return false;
        const value = declaration.value orelse return false;
        if (self.tree.tag(value) != .import_statement) return false;
        const statement = self.tree.importStatement(value).?;
        try self.module_aliases.append(.{
            .name = try self.writer.addString(self.tree.tokenTextFromSource(self.source, declaration.name_token)),
            .path = try self.writer.addString(self.tree.tokenTextFromSource(self.source, statement.path_token)),
        });
        return true;
    }

    fn lowerImport(self: *Context, node: syn.NodeIndex, expected: ?entities.ModuleTypeId) !Lowered {
        const statement = self.tree.importStatement(node).?;
        const path = self.tree.tokenTextFromSource(self.source, statement.path_token);
        return self.pending(node, .{ .resolve_import = .{
            .node = self.nextNodeId(),
            .path = try self.writer.addString(path),
        } }, expected);
    }

    fn valuePosition(self: *Context, node: syn.NodeIndex, value: Lowered) !Lowered {
        if (self.suppress_implicit_copies) return value;
        const needs_copy = switch (self.graph.semantic.nodes.items[@intFromEnum(value.node)]) {
            .resolved => |item| switch (item.content) {
                .binding_use, .struct_field_access, .choice_payload_access, .array_index, .dereference => true,
                else => false,
            },
            .pending => |operation_id| switch (self.graph.semantic.pending_operations.items[@intFromEnum(operation_id)]) {
                .resolve_name_use, .resolve_field, .resolve_choice_payload, .resolve_index => true,
                else => false,
            },
        };
        if (!needs_copy) return value;
        return self.pending(node, .{ .resolve_copy = .{
            .node = self.nextNodeId(),
            .value = value.node,
        } }, value.ty);
    }

    fn pending(self: *Context, node: syn.NodeIndex, operation: entities.PendingOperation, ty: ?entities.ModuleTypeId) !Lowered {
        _ = node;
        const id = try self.writer.addPendingNode(operation);
        return .{ .node = id, .ty = ty };
    }

    fn resolved(self: *Context, node: syn.NodeIndex, ty: ?entities.ModuleTypeId, content: entities.ResolvedNode.Content) !Lowered {
        return .{ .node = try self.writer.addResolvedNode(.{ .source = self.sourceRef(node), .ty = ty, .content = content }), .ty = ty };
    }

    fn resolvedVoid(self: *Context, node: syn.NodeIndex, content: entities.ResolvedNode.Content) !Lowered {
        return self.resolved(node, try self.builtin(.Void), content);
    }

    fn typeLowerer(self: *Context) type_lowerer.Context {
        return .{
            .graph = self.graph,
            .writer = &self.writer,
            .file_index = self.file_index,
            .tree = self.tree,
            .source = self.source,
            .module_aliases = self.module_aliases.items,
            .generated_source = self.generated_source,
        };
    }

    fn lowerType(self: *Context, node: syn.NodeIndex) !entities.ModuleTypeId {
        var lowerer = self.typeLowerer();
        return lowerer.lower(node);
    }

    fn builtin(self: *Context, value: primitives.BuiltinType) !entities.ModuleTypeId {
        for (0..views.typeCount(self.graph)) |index| {
            const id: entities.ModuleTypeId = @enumFromInt(@as(u32, @intCast(index)));
            switch (try views.typeView(self.graph, id)) {
                .resolved => |candidate| switch (candidate) {
                    .builtin => |builtin_value| if (builtin_value == value) return id,
                    else => {},
                },
                .external => {},
            }
        }
        return self.writer.addResolvedType(.{ .builtin = value });
    }

    fn sourceRef(self: *const Context, node: syn.NodeIndex) primitives.SourceRef {
        return self.generated_source orelse .{ .file_index = self.file_index, .offset = self.tree.location(node).offset };
    }

    fn nextNodeId(self: *const Context) entities.ModuleNodeId {
        return @enumFromInt(@as(u32, @intCast(self.graph.semantic.nodes.items.len)));
    }

    fn seedGlobalBindings(self: *Context) !void {
        self.bindings.clearRetainingCapacity();
        for (self.graph.semantic.declaration_bindings.items) |relation| {
            const declaration = self.graph.declarations.items[@intFromEnum(relation.declaration)];
            const binding = self.graph.semantic.bindings.items[@intFromEnum(relation.binding)];
            try self.bindings.append(.{
                .name = declaration.name,
                .id = relation.binding,
                .ty = if (views.bindingTypeUnresolved(self.graph, relation.binding)) null else binding.ty,
            });
        }
    }

    fn seedGlobalModuleAliases(self: *Context) !void {
        self.module_aliases.clearRetainingCapacity();
        for (self.graph.semantic.module_aliases.items) |alias| {
            const declaration = self.graph.declarations.items[@intFromEnum(alias.declaration)];
            try self.module_aliases.append(.{ .name = declaration.name, .path = alias.path });
        }
    }

    fn moduleAliasPath(self: *const Context, name: []const u8) ?primitives.StringRange {
        var index = self.module_aliases.items.len;
        while (index != 0) {
            index -= 1;
            const alias = self.module_aliases.items[index];
            if (std.mem.eql(u8, self.graph.text(alias.name), name)) return alias.path;
        }
        return null;
    }

    fn modulePathForQualifier(self: *Context, token: syn.TokenIndex, member: syn.TokenIndex) !primitives.StringRange {
        const spelling = self.tree.tokenTextFromSource(self.source, token);
        const path = if (self.moduleAliasPath(spelling)) |root|
            try @import("qualified_path.zig").build(self.allocator, self.tree, self.source, token, member, self.graph.text(root))
        else
            try @import("qualified_path.zig").symbolic(self.allocator, self.tree, self.source, token, member);
        defer self.allocator.free(path);
        return self.writer.addString(path);
    }

    fn pushScope(self: *Context) !void {
        try self.scope_marks.append(.{
            .bindings = self.bindings.items.len,
            .refinements = self.refinements.items.len,
            .module_aliases = self.module_aliases.items.len,
        });
    }
    fn popScope(self: *Context) void {
        const mark = self.scope_marks.pop().?;
        self.bindings.shrinkRetainingCapacity(mark.bindings);
        self.refinements.shrinkRetainingCapacity(mark.refinements);
        self.module_aliases.shrinkRetainingCapacity(mark.module_aliases);
    }
    fn lookupRefinement(self: *const Context, name: []const u8) ?RefinedValue {
        var index = self.refinements.items.len;
        while (index != 0) {
            index -= 1;
            if (std.mem.eql(u8, self.graph.text(self.refinements.items[index].name), name))
                return self.refinements.items[index];
        }
        return null;
    }
    fn lookupBinding(self: *const Context, name: []const u8) ?NamedBinding {
        var index = self.bindings.items.len;
        while (index != 0) {
            index -= 1;
            if (std.mem.eql(u8, self.graph.text(self.bindings.items[index].name), name)) return self.bindings.items[index];
        }
        return null;
    }
};

test "module body lowerer keeps unresolved expression types explicit" {
    try std.testing.expect(@sizeOf(Lowered) <= 12);
}
