const std = @import("std");
const primitives = @import("schema.zig");
const safety = @import("../safety/safety_facts.zig");
const syntax = @import("../../3_syntax/syntax_tree.zig");

/// Trusted declarations are identified only in the bundled core. Signature
/// text is compared without spacing and comments, so this table
/// describes the complete source-level interface, including generic type
/// parameters, argument names/modes and output shape. Runtime safety effects
/// are the Transfer below and are selected by the same primitive identity.
/// Metadata-only declarations set function flags without replacing body safety.
pub const Spec = struct {
    primitive: primitives.SafetyPrimitive = .none,
    flags: primitives.FunctionFlags = .{},
    acquisition_failure: ?primitives.AcquisitionFailure = null,
    path: []const u8,
    name: []const u8,
    signatures: []const []const u8,
    declaration: enum { body, extern_function } = .body,
    operating_systems: []const std.Target.Os.Tag = &.{},
};

pub const specs = [_]Spec{
    .{ .primitive = .trusted_concurrent_view, .path = "core/concurrency/ConcurrentAlias.rg", .name = "trusted_concurrent_view", .signatures = &.{"#(.T: Type)(.shared: $$&T) -> (.view: &T)"} },
    .{ .primitive = .recover_ordinary, .path = "core/concurrency/ConcurrentAlias.rg", .name = "recover_ordinary", .signatures = &.{"#(.T: Type)(.owner: $&T) -> ()"} },
    .{ .primitive = .execution_begin, .path = "core/memory/execution_access.rg", .name = "execution_begin", .signatures = &.{"#(.t: Type)(.storage: $&t) -> (.witness: ExecutionWitness)"} },
    .{ .primitive = .trusted_execution_complete, .path = "core/memory/execution_access.rg", .name = "trusted_execution_complete", .signatures = &.{"#(.t: Type)(.storage: $&t, .witness: ExecutionWitness) -> ()"} },
    .{ .primitive = .execution_start, .path = "core/memory/execution_access.rg", .name = "_execution_start", .signatures = &.{"(.offer: _ExecutionOffer, .ffi: $&ForeignFunctionInterface, .inline_run: CInt) -> (.receipt: _ExecutionReceipt)"} },
    .{ .primitive = .execution_refuse, .path = "core/memory/execution_access.rg", .name = "_execution_refuse", .signatures = &.{"(.offer: $&_ExecutionOffer) -> ()"} },
    .{ .primitive = .execution_lend, .path = "core/memory/execution_access.rg", .name = "_execution_lend", .signatures = &.{"#(.t: Type, .output: Type)(.inputs: $&t, .entry: _TaskEntry) -> (.offer: _ExecutionOffer)"} },
    .{ .primitive = .execution_transfer, .path = "core/memory/execution_access.rg", .name = "_execution_transfer", .signatures = &.{"#(.t: Type, .F: Function)(.inputs: &t, .entry: _TaskEntry, .slot: UIntNative) -> (.offer: _ExecutionOffer)"} },
    .{ .primitive = .task_input_handoff, .path = "core/tasks/future.rg", .name = "_retire_task_input", .signatures = &.{"#(.T: Type)(.value: T) -> ()"} },
    .{ .primitive = .require_task_input_transfer, .path = "core/tasks/future.rg", .name = "_require_task_input_transfer", .signatures = &.{"#(.T: Type)(.value: &T) -> ()"} },
    .{ .primitive = .bind_task_output, .path = "core/tasks/owned_output.rg", .name = "_bind_task_output", .signatures = &.{"(.slot: UIntNative, .receipt: &_ExecutionOffer) -> (.result: UIntNative)"} },
    .{ .primitive = .recover_task_output_evidence, .path = "core/tasks/owned_output.rg", .name = "_recover_task_output_evidence", .signatures = &.{"#(.T: Type, .Receipt: Type)(.value: T, .receipt: &Receipt) -> (.result: T)"} },
    .{ .primitive = .require_task_output_transfer, .path = "core/tasks/future.rg", .name = "_require_task_output_transfer", .signatures = &.{"#(.T: Type, .F: Function)(.value: &T) -> ()"} },
    .{ .primitive = .execution_complete, .path = "core/memory/execution_access.rg", .name = "_execution_complete", .signatures = &.{"(.receipt: $&_ExecutionReceipt, .ffi: $&ForeignFunctionInterface, .release: Bool = false) -> ()"} },
    .{ .primitive = .execution_output, .path = "core/memory/execution_access.rg", .name = "_initialize_task_output", .signatures = &.{"#(.t: Type)(.invocation: _ExecutionInvocation, .value: t) -> ()"} },
    .{ .primitive = .execution_input, .path = "core/memory/execution_access.rg", .name = "_execution_input", .signatures = &.{"#(.t: Type)(.invocation: _ExecutionInvocation, .anchor: &Any) -> (.reference: $&t)"} },
    .{ .primitive = .prepare_storage_metadata, .path = "core/memory/heap_allocation/allocation_metadata.rg", .name = "_prepare_storage_metadata", .signatures = &.{"#(.t: Type)(.window: _StorageWindow) -> (.state: UIntNative)"} },
    .{ .primitive = .allocation_metadata_layout, .path = "core/memory/heap_allocation/allocation_metadata.rg", .name = "_allocation_metadata_layout", .signatures = &.{"#(.t: Type)() -> (.layout: _AllocationMetadataLayout)"} },
    .{ .flags = .{ .is_acquisition_discard = true }, .path = "core/memory/acquisition_receipt.rg", .name = "_discard_acquisition", .signatures = &.{"(.self: $&_AcquisitionReceipt) -> ()"} },
    .{ .flags = .{ .is_source_location_id = true }, .path = "core/errors/source_location.rg", .name = "error_location_id", .signatures = &.{"() -> (.location: SourceLocationId)"} },
    .{ .flags = .{ .is_source_location_resolver = true }, .path = "core/errors/source_location.rg", .name = "source_location", .signatures = &.{"(.id: SourceLocationId) -> (.location: SourceLocation)"} },
    .{ .primitive = .float_math, .path = "core/numbers/math.rg", .name = "_float_math", .signatures = &.{"#(.t: Type: Float)(.operation: UInt32, .left: t, .right: t) -> (.result: t)"} },
    .{ .primitive = .establish_inherited_reference, .path = "core/memory/heap_allocation/RawPointer.rg", .name = "trusted_establish_inherited_reference", .signatures = &.{"#(.t: Type)(.raw: RawPointer#(.t: t), .root: &Any) -> (.reference: $&t)"} },
    .{ .primitive = .require_storage_capability, .path = "core/memory/heap_allocation/AcquiredStorage.rg", .name = "_require_storage_capability", .signatures = &.{"(.address: UIntNative) -> ()"} },
    .{ .primitive = .establish_inherited_storage, .path = "core/memory/heap_allocation/RawPointer.rg", .name = "trusted_establish_inherited_storage", .signatures = &.{"(.address: UIntNative, .root: &Any) -> (.raw: RawPointer#(.t: UInt8))"} },
    .{ .primitive = .require_live_storage, .path = "core/memory/heap_allocation/RawPointer.rg", .name = "_require_live_storage", .signatures = &.{"(.storage: RawPointer#(.t: UInt8)) -> ()"} },
    .{ .primitive = .reference_offset, .path = "core/memory/heap_allocation/RawPointer.rg", .name = "trusted_reference_offset", .signatures = &.{"#(.t: Type)(.base: &t, .elements: UIntNative) -> (.reference: &t)"} },
    .{ .primitive = .mutable_reference_offset, .path = "core/memory/heap_allocation/RawPointer.rg", .name = "trusted_mutable_reference_offset", .signatures = &.{"#(.t: Type)(.base: $&t, .elements: UIntNative) -> (.reference: $&t)"} },
    .{ .primitive = .reinterpret_reference, .path = "core/memory/heap_allocation/RawPointer.rg", .name = "trusted_reinterpret_reference", .signatures = &.{"#(.from: Type, .to: Type)(.base: &from) -> (.reference: &to)"} },
    .{ .primitive = .mutable_reinterpret_reference, .path = "core/memory/heap_allocation/RawPointer.rg", .name = "trusted_mutable_reinterpret_reference", .signatures = &.{"#(.from: Type, .to: Type)(.base: $&from) -> (.reference: $&to)"} },
    .{ .primitive = .read_reference, .path = "core/memory/heap_allocation/RawPointer.rg", .name = "read_reference", .signatures = &.{"#(.t: Type)(.base: $&t) -> (.reference: &t)"} },
    .{ .primitive = .retire_storage, .path = "core/memory/heap_allocation/RawPointer.rg", .name = "_retire_storage", .signatures = &.{"(.storage: RawPointer#(.t: UInt8)) -> ()"} },
    .{ .primitive = .establish_storage, .path = "core/memory/heap_allocation/RawPointer.rg", .name = "_establish_storage", .signatures = &.{"(.address: UIntNative, .extent: UIntNative, .size: UIntNative, .alignment: UIntNative, .root: &Any) -> (.raw: RawPointer#(.t: UInt8))"} },
    .{ .primitive = .select_storage, .path = "core/memory/heap_allocation/allocation_slots.rg", .name = "_select_storage", .signatures = &.{"#(.t: Type)(.window: _StorageWindow, .slot: RawPointer#(.t: t), .anchor: &Any, .index: ?UIntNative) -> (.reference: $&t)"} },
    .{ .primitive = .native_allocated_storage, .operating_systems = &.{ .linux, .macos }, .acquisition_failure = .one, .path = "core/platforms/posix/page_mapping.rg", .name = "_memory_acquire_aligned", .signatures = &.{"(.length: UIntNative, .alignment: UIntNative, .ffi: $&ForeignFunctionInterface) -> (.address: UIntNative)"} },
    .{ .primitive = .native_allocated_storage, .operating_systems = &.{.windows}, .acquisition_failure = .maximum_address, .path = "core/platforms/windows/page_mapping.rg", .name = "_memory_acquire_aligned", .signatures = &.{"(.length: UIntNative, .alignment: UIntNative) -> (.address: UIntNative)"}, .declaration = .extern_function },
    .{ .primitive = .native_allocated_storage, .acquisition_failure = .zero, .path = "core/memory/heap_allocation/AcquiredStorage.rg", .name = "_acquire_zeroed_c_heap", .signatures = &.{"(.alignment: UIntNative, .size: UIntNative, .ffi: $&ForeignFunctionInterface) -> (.address: UIntNative)"} },
    .{ .primitive = .relocate, .path = "core/memory/relocation.rg", .name = "relocate", .signatures = &.{"#(.t: Type)(.source: $&t, .destination: $&t) -> ()"} },
    .{ .primitive = .restrict_reference, .path = "core/memory/validity_dependency.rg", .name = "restrict_reference", .signatures = &.{"#(.t: Type)(.input: t, .on: &Any) -> (.reference: t)"} },
    .{ .primitive = .depend_on, .path = "core/memory/validity_dependency.rg", .name = "depend_on", .signatures = &.{"#(.t: Type)(.value: t, .on: &Any) -> (.result: t)"} },
    .{ .primitive = .trusted_opaque_move, .path = "core/memory/opaque_ownership.rg", .name = "trusted_opaque_move", .signatures = &.{"#(.t: Type)(.destination: $&t, .source: t) -> ()"} },
    .{ .primitive = .trusted_opaque_move_in, .path = "core/memory/opaque_ownership.rg", .name = "trusted_opaque_move_in", .signatures = &.{"#(.t: Type, .storage_type: Type)(.storage: $&storage_type, .destination: $&t, .source: t) -> ()"} },
    .{ .primitive = .trusted_opaque_move_out, .path = "core/memory/opaque_ownership.rg", .name = "trusted_opaque_move_out", .signatures = &.{"#(.t: Type, .storage_type: Type)(.storage: $&storage_type, .slot: $&t) -> (.result: t)"} },
    .{ .primitive = .trusted_opaque_relocate, .path = "core/memory/opaque_ownership.rg", .name = "trusted_opaque_relocate", .signatures = &.{"#(.t: Type)(.source: $&t, .destination: $&t) -> ()"} },
    .{ .primitive = .trusted_opaque_drop, .path = "core/memory/opaque_ownership.rg", .name = "trusted_opaque_drop", .signatures = &.{
        "#(.t: Type)(.slot: $&t) -> ()",
    } },
    .{ .primitive = .trusted_opaque_borrow, .path = "core/memory/opaque_ownership.rg", .name = "trusted_opaque_borrow", .signatures = &.{"#(.t: Type)(.slot: &t, .on: &Any) -> (.reference: &t)"} },
    .{ .primitive = .trusted_opaque_borrow, .path = "core/memory/opaque_ownership.rg", .name = "trusted_opaque_borrow_mutable", .signatures = &.{"#(.t: Type)(.slot: $&t, .on: &Any) -> (.reference: $&t)"} },
    .{ .primitive = .trusted_opaque_mark_empty, .path = "core/memory/opaque_ownership.rg", .name = "trusted_opaque_mark_empty", .signatures = &.{"#(.t: Type)(.storage: $&t) -> ()"} },
    .{ .primitive = .raw_released_storage, .path = "core/libc/libc.rg", .name = "_free", .signatures = &.{"(.address: UIntNative) -> ()"}, .declaration = .extern_function },
    .{ .primitive = .raw_released_storage, .path = "core/libc/libc.rg", .name = "_aligned_free", .signatures = &.{"(.address: UIntNative) -> ()"}, .declaration = .extern_function },
    .{ .primitive = .raw_allocated_storage, .acquisition_failure = .zero, .path = "core/libc/libc.rg", .name = "_malloc", .signatures = &.{"(.size: UIntNative) -> (.address: UIntNative)"}, .declaration = .extern_function },
    .{ .primitive = .raw_allocated_storage, .acquisition_failure = .zero, .path = "core/libc/libc.rg", .name = "_aligned_alloc", .signatures = &.{"(.alignment: UIntNative, .size: UIntNative) -> (.address: UIntNative)"}, .declaration = .extern_function },
};

comptime {
    @setEvalBranchQuota(10000);
    for (std.meta.fields(primitives.SafetyPrimitive)) |field| {
        const primitive: primitives.SafetyPrimitive = @enumFromInt(field.value);
        if (primitive == .none) continue;
        var count: usize = 0;
        for (specs) |spec| if (spec.primitive == primitive) {
            count += 1;
        };
        if (count == 0) @compileError("each safety primitive needs a registry specification");
    }
    for (specs, 0..) |spec, index| {
        const creates_receipt = spec.primitive == .native_allocated_storage or spec.primitive == .raw_allocated_storage;
        if ((spec.acquisition_failure != null) != creates_receipt)
            @compileError("each acquisition declaration must identify its failure result");
        for (specs[index + 1 ..]) |other| {
            if (std.mem.eql(u8, spec.path, other.path) and std.mem.eql(u8, spec.name, other.name))
                @compileError("safety primitive declarations must have unique paths and names");
        }
    }
}

pub fn findBundled(name: []const u8, path: []const u8) ?Spec {
    for (specs) |spec| {
        if (matchesPath(spec, path) and std.mem.eql(u8, name, spec.name))
            return spec;
    }
    return null;
}

pub fn matchesPath(spec: Spec, path: []const u8) bool {
    if (path.len < spec.path.len) return false;
    const start = path.len - spec.path.len;
    if (start > 0 and path[start - 1] != '/' and path[start - 1] != '\\') return false;
    for (path[start..], spec.path) |actual, expected| {
        if (actual == expected) continue;
        if (expected == '/' and actual == '\\') continue;
        return false;
    }
    return true;
}

pub fn signatureMatches(spec: Spec, tree: *const syntax.FileSyntaxTree, source: []const u8, function: syntax.FunctionDeclaration) bool {
    if (function.is_once or (function.body != null) != (spec.declaration == .body)) return false;
    const name_index: usize = @intFromEnum(function.name_token);
    const name_start: usize = tree.tokenLocation(function.name_token).offset;
    var start = name_start + spec.name.len;
    skipWhitespaceAndComments(source, &start);
    if (std.mem.startsWith(u8, source[start..], ":=")) {
        start += 2;
        skipWhitespaceAndComments(source, &start);
    }
    const output_index: usize = @intFromEnum(tree.mainToken(function.output));
    if (output_index <= name_index or output_index >= tree.tokens.len) return false;
    var depth: usize = 0;
    for (output_index..tree.tokens.len) |index| {
        switch (tree.tokens.items(.content)[index]) {
            .open_parenthesis => depth += 1,
            .close_parenthesis => {
                if (depth == 0) return false;
                depth -= 1;
                if (depth == 0) {
                    const end: usize = tree.tokens.items(.location)[index].offset + 1;
                    if (end > source.len or start > end) return false;
                    for (spec.signatures) |expected| if (sameSignature(source[start..end], expected)) {
                        if (spec.declaration == .extern_function and !externTrailerMatches(source[end..])) return false;
                        return true;
                    };
                    return false;
                }
            },
            else => {},
        }
    }
    return false;
}

fn externTrailerMatches(remaining: []const u8) bool {
    const line_end = std.mem.indexOfScalar(u8, remaining, '\n') orelse remaining.len;
    return sameSignature(remaining[0..line_end], ": ExternFunction");
}

fn sameSignature(actual: []const u8, expected: []const u8) bool {
    var actual_index: usize = 0;
    var expected_index: usize = 0;
    while (true) {
        skipTrivia(actual, &actual_index);
        skipTrivia(expected, &expected_index);
        if (actual_index == actual.len or expected_index == expected.len)
            return actual_index == actual.len and expected_index == expected.len;
        if (actual[actual_index] != expected[expected_index]) return false;
        actual_index += 1;
        expected_index += 1;
    }
}

fn skipTrivia(source: []const u8, index: *usize) void {
    while (index.* < source.len) {
        skipWhitespaceAndComments(source, index);
        if (index.* < source.len and source[index.*] == ',') {
            var next = index.* + 1;
            skipWhitespaceAndComments(source, &next);
            if (next < source.len and source[next] == ')') {
                index.* = next;
            } else return;
        } else return;
    }
}

fn skipWhitespaceAndComments(source: []const u8, index: *usize) void {
    while (index.* < source.len) {
        if (std.ascii.isWhitespace(source[index.*])) {
            index.* += 1;
        } else if (index.* + 1 < source.len and source[index.*] == '-' and source[index.* + 1] == '-') {
            while (index.* < source.len and source[index.*] != '\n') index.* += 1;
        } else return;
    }
}

test "primitive signature comparison preserves operand order and modes" {
    const expected = "#(.t: Type)(.value: t, .on: &Any) -> (.result: t)";
    try std.testing.expect(sameSignature(
        "#(.t: Type)(.value: t, .on: &Any,) -> (.result: t)",
        expected,
    ));
    try std.testing.expect(!sameSignature(
        "#(.t: Type)(.on: &Any, .value: t) -> (.result: t)",
        expected,
    ));
    try std.testing.expect(!sameSignature(
        "#(.t: Type)(.value: t, .on: $&Any) -> (.result: t)",
        expected,
    ));
}

/// Primitive semantics shared by concrete checking and symbolic summary
/// inference. Each pass interprets these operations in its own state model;
/// adding a primitive requires deciding its effects in one place.
pub const Transfer = struct {
    value: Value,
    consumes_storage_input: ?u32 = null,
    observed_storage_input: ?safety.InputPath = null,
    requires_storage_input: ?u32 = null,
    required_live_inputs: []const safety.InputPath = &.{},
    input: Input = .none,
    opaque_state: Opaque = .none,

    pub const Value = enum {
        empty,
        raw_storage,
        inherited_reference,
        inherited_storage,
        fresh_storage,
        retire_storage,
        selected_storage,
        reference_copy,
        reference_view,
        restrict_reference,
        depend_on,
        relocate,
        opaque_move,
        opaque_move_out,
        opaque_relocate,
        opaque_mark_empty,
        opaque_drop,
        execution_lend,
        execution_complete,
        execution_input,
    };

    pub const Input = enum { none, consume_opaque_owner, relocate, ignore };
    pub const Opaque = enum { none, clear_empty, store_hidden, relocate_hidden, mark_empty };
};

/// The second argument selects static task evidence. The runtime value
/// and its existing reference representation come from the first argument.
pub fn taskOutputIdentity(primitive: primitives.SafetyPrimitive) bool {
    return primitive == .bind_task_output or primitive == .recover_task_output_evidence;
}

pub fn forPrimitive(primitive: primitives.SafetyPrimitive) Transfer {
    return switch (primitive) {
        .require_storage_capability => .{ .value = .empty, .requires_storage_input = 0 },
        .execution_begin, .execution_lend, .execution_transfer, .execution_start => .{ .value = .execution_lend },
        .execution_refuse, .trusted_execution_complete, .execution_complete => .{ .value = .execution_complete },
        .execution_input => .{ .value = .execution_input },
        .execution_output, .none, .recover_ordinary, .float_math, .allocation_metadata_layout, .prepare_storage_metadata, .task_input_handoff, .require_task_input_transfer, .require_task_output_transfer, .recover_task_output_evidence, .bind_task_output => .{ .value = .empty },
        // Physical release identity selects an execution boundary. Language
        // consumption remains in checked allocation-owner cleanup, not raw ABI.
        .raw_released_storage => .{ .value = .empty },
        .raw_allocated_storage => .{ .value = .raw_storage },
        // Body-backed page acquisition retains the Argi UIntNative ABI;
        // libc acquisition identity also selects its pointer-return ABI.
        .native_allocated_storage => .{ .value = .raw_storage },
        .trusted_concurrent_view => .{ .value = .reference_copy },
        .establish_inherited_reference => .{ .value = .inherited_reference, .required_live_inputs = &.{.{ .input_index = 1 }} },
        .establish_inherited_storage => .{ .value = .inherited_storage, .consumes_storage_input = 0, .required_live_inputs = &.{.{ .input_index = 1 }} },
        .retire_storage => .{ .value = .retire_storage, .observed_storage_input = .{ .input_index = 0 } },
        .establish_storage => .{ .value = .fresh_storage, .consumes_storage_input = 0, .required_live_inputs = &.{.{ .input_index = 4 }} },
        .select_storage => .{ .value = .selected_storage, .observed_storage_input = window_backing, .required_live_inputs = &.{.{ .input_index = 2 }} },
        .require_live_storage => .{ .value = .empty, .observed_storage_input = .{ .input_index = 0 } },
        .reference_offset, .mutable_reference_offset, .reinterpret_reference, .mutable_reinterpret_reference => .{ .value = .reference_view },
        .read_reference => .{ .value = .reference_copy },
        .trusted_opaque_borrow, .restrict_reference => .{ .value = .restrict_reference },
        .depend_on => .{ .value = .depend_on },
        .relocate => .{ .value = .relocate, .input = .relocate },
        .trusted_opaque_move => .{
            .value = .opaque_move,
            .input = .consume_opaque_owner,
            .opaque_state = .clear_empty,
        },
        .trusted_opaque_move_in => .{
            .value = .opaque_move,
            .input = .consume_opaque_owner,
            .opaque_state = .store_hidden,
            .required_live_inputs = &.{.{ .input_index = 0 }},
        },
        .trusted_opaque_move_out => .{ .value = .opaque_move_out, .required_live_inputs = &.{.{ .input_index = 0 }} },
        .trusted_opaque_relocate => .{ .value = .opaque_relocate, .input = .ignore, .opaque_state = .relocate_hidden },
        .trusted_opaque_drop => .{ .value = .opaque_drop },
        .trusted_opaque_mark_empty => .{ .value = .opaque_mark_empty, .opaque_state = .mark_empty, .required_live_inputs = &.{.{ .input_index = 0 }} },
    };
}

/// Ordinary memory touched by the primitive itself, independently of ownership
/// and validity transitions. Null preserves unknown/latent accesses. Empty means
/// no access through arguments; argument evaluation still has its own effects.
const relocation_accesses = blk: {
    const steps = @import("../safety/relocation_semantics.zig").steps;
    var count: usize = 0;
    for (steps) |step| {
        if (step.action == .require_write) count += 1;
    }
    var accesses: [count]safety.InputAccess = undefined;
    var index: usize = 0;
    for (steps) |step| {
        if (step.action != .require_write) continue;
        accesses[index] = .{ .target = .{ .input_index = step.port }, .mode = .write };
        index += 1;
    }
    break :blk accesses;
};

// The window ABI carries the original reservation separately from the
// numeric payload offset. Both selection and preparation use that witness.
const window_backing: safety.InputPath = .{ .input_index = 0, .projections = &.{.{ .field = 0 }} };

pub fn memoryAccesses(primitive: primitives.SafetyPrimitive) ?[]const safety.InputAccess {
    return switch (primitive) {
        .execution_output => null,
        .float_math,
        .allocation_metadata_layout,
        .establish_inherited_reference,
        .establish_inherited_storage,
        .require_storage_capability,
        .reference_offset,
        .mutable_reference_offset,
        .reinterpret_reference,
        .mutable_reinterpret_reference,
        .read_reference,
        .establish_storage,
        .retire_storage,
        .trusted_opaque_borrow,
        .restrict_reference,
        .depend_on,
        .trusted_concurrent_view,
        .recover_ordinary,
        .execution_input,
        .task_input_handoff,
        .require_task_input_transfer,
        .require_task_output_transfer,
        .recover_task_output_evidence,
        .bind_task_output,
        .trusted_opaque_mark_empty,
        .require_live_storage,
        => &.{},
        // Both native page acquisition adapters select fresh OS storage.
        // Their scalar inputs cannot designate a range owned by the caller.
        .native_allocated_storage, .raw_allocated_storage => &.{},
        .select_storage => &.{},
        .prepare_storage_metadata => &.{.{ .target = window_backing, .mode = .write, .backing = true }},
        .execution_begin, .trusted_execution_complete => &.{},
        .execution_lend, .execution_transfer => &.{.{ .target = .{ .input_index = 0 }, .mode = .read }},
        .execution_refuse, .execution_complete => &.{.{ .target = .{ .input_index = 0 }, .mode = .write }},
        inline .trusted_opaque_move, .trusted_opaque_move_in, .trusted_opaque_move_out, .trusted_opaque_relocate => |op| comptime opaqueTransfer(op).?.accesses(),
        .relocate => &relocation_accesses,
        // Selected cleanup may touch captured or opaque resources beyond
        // its direct input slots. Raw storage ABI
        // operations also lack a language storage identity for their addresses.
        .none,
        .trusted_opaque_drop,
        .execution_start,
        .raw_released_storage,
        => null,
    };
}

/// A universal whole-reference identity guarantee. Offsets and type-changing
/// views may retain backing, but cannot publish this stronger relation.
pub fn forwardsIdenticalReference(graph: *const @import("../global/graph.zig").GlobalSemanticGraph, function: @import("../global/graph.zig").Function) bool {
    if (referenceStorage(graph, function) != .whole) return false;
    return @import("../global/types.zig").equal(graph, graph.fields.items[function.input.start].ty, graph.fields.items[function.output.start].ty);
}

/// A view can preserve a storage footprint without preserving the type
/// of its referent. It inherits the original observation and all its
/// access checks. It never grants initialization or fresh authority.
pub fn preservesReferenceStorage(graph: *const @import("../global/graph.zig").GlobalSemanticGraph, function: @import("../global/graph.zig").Function) bool {
    return referenceStorage(graph, function) != .unknown;
}

pub const ReferenceStorage = enum { unknown, footprint, whole };

pub fn referenceStorage(graph: *const @import("../global/graph.zig").GlobalSemanticGraph, function: @import("../global/graph.zig").Function) ReferenceStorage {
    switch (function.safety_primitive) {
        .reinterpret_reference, .mutable_reinterpret_reference, .read_reference, .trusted_concurrent_view => {},
        else => return .unknown,
    }
    if (function.input.len != 1 or function.output.len != 1) return .unknown;
    const input = graph.semanticType(graph.fields.items[function.input.start].ty);
    const output = graph.semanticType(graph.fields.items[function.output.start].ty);
    if (input != .pointer or output != .pointer) return .unknown;
    const types = @import("../global/types.zig");
    if (types.equal(graph, input.pointer.child, output.pointer.child)) return .whole;
    if (output.pointer.mutability != .read_only) return .unknown;
    // Erasure keeps the complete observation, including its lifetime bounds.
    // It exposes no new typed contents and cannot be reversed by a copy.
    const source = graph.semanticType(input.pointer.child);
    if (source == .builtin and source.builtin == .Any) return .unknown;
    const child = graph.semanticType(output.pointer.child);
    if (child == .builtin and child.builtin == .Any) return .whole;
    // The trusted caller still establishes representation validity. Only
    // a whole-object read of plain data can use the original footprint.
    // Equal byte counts cannot justify fabricating references or custody.
    if (function.safety_primitive != .reinterpret_reference) return .unknown;
    const shape = @import("../safety/value_shape.zig");
    if (!shape.isPlainValue(graph, input.pointer.child) or !shape.isPlainValue(graph, output.pointer.child)) return .unknown;
    const from = types.layoutOf(graph, input.pointer.child) catch return .unknown;
    const to = types.layoutOf(graph, output.pointer.child) catch return .unknown;
    return if (from.size == to.size and from.alignment >= to.alignment) .footprint else .unknown;
}

/// A transfer moves one payload between two endpoints. The storage
/// argument names the retention domain and is never the payload slot.
pub const OpaqueTransfer = struct {
    source: union(enum) { value: u32, slot: u32 },
    destination: union(enum) { slot: u32, result },
    storage: ?u32 = null,

    pub const Cleanup = struct { input: u32, enabled: bool };

    // Relocation updates both referents in its own backend instruction.
    pub fn cleanup(self: OpaqueTransfer) ?Cleanup {
        if (self.source == .value) return .{ .input = self.destination.slot, .enabled = true };
        if (self.destination == .result) return .{ .input = self.source.slot, .enabled = false };
        return null;
    }

    fn write(input: u32) safety.InputAccess {
        return .{ .target = .{ .input_index = input }, .mode = .write };
    }

    fn accesses(comptime self: OpaqueTransfer) []const safety.InputAccess {
        return switch (self.source) {
            .value => &.{write(self.destination.slot)},
            .slot => |source| switch (self.destination) {
                .result => &.{write(source)},
                .slot => |target| &.{ write(source), write(target) },
            },
        };
    }
};

pub fn opaqueTransfer(primitive: primitives.SafetyPrimitive) ?OpaqueTransfer {
    return switch (primitive) {
        .trusted_opaque_move => .{ .source = .{ .value = 1 }, .destination = .{ .slot = 0 } },
        .trusted_opaque_move_in => .{ .storage = 0, .source = .{ .value = 2 }, .destination = .{ .slot = 1 } },
        .trusted_opaque_move_out => .{ .storage = 0, .source = .{ .slot = 1 }, .destination = .result },
        .trusted_opaque_relocate => .{ .source = .{ .slot = 0 }, .destination = .{ .slot = 1 } },
        else => null,
    };
}

pub fn opaqueCleanupTransition(primitive: primitives.SafetyPrimitive) ?OpaqueTransfer.Cleanup {
    if (primitive == .trusted_opaque_drop) return .{ .input = 0, .enabled = false };
    return (opaqueTransfer(primitive) orelse return null).cleanup();
}

pub const OpaqueMoveOperands = struct {
    destination: u32,
    owner: usize,
    storage: ?usize,
};

pub fn opaqueMoveOperands(primitive: primitives.SafetyPrimitive, argument_count: usize) ?OpaqueMoveOperands {
    const transfer = opaqueTransfer(primitive) orelse return null;
    if (transfer.source != .value or transfer.source.value >= argument_count) return null;
    return .{ .destination = transfer.destination.slot, .owner = transfer.source.value, .storage = if (transfer.storage) |index| index else null };
}

test "opaque move operand identity survives additional capability inputs" {
    try std.testing.expectEqual(@as(usize, 1), opaqueMoveOperands(.trusted_opaque_move, 4).?.owner);
    try std.testing.expectEqual(@as(usize, 2), opaqueMoveOperands(.trusted_opaque_move_in, 4).?.owner);
    try std.testing.expectEqual(@as(?usize, 0), opaqueMoveOperands(.trusted_opaque_move_in, 4).?.storage);
    for ([_]primitives.SafetyPrimitive{ .trusted_opaque_move, .trusted_opaque_move_in }) |primitive| {
        const destination = opaqueMoveOperands(primitive, 4).?.destination;
        try std.testing.expectEqual(destination, memoryAccesses(primitive).?[0].target.input_index);
        try std.testing.expectEqual(destination, opaqueCleanupTransition(primitive).?.input);
    }
    try std.testing.expectEqual(null, opaqueMoveOperands(.trusted_opaque_move_in, 2));
    try std.testing.expectEqual(null, opaqueMoveOperands(.relocate, 4));
}

test "opaque transfer footprints distinguish payload slots from retention domains" {
    const extract = memoryAccesses(.trusted_opaque_move_out).?;
    try std.testing.expectEqual(1, extract.len);
    try std.testing.expectEqual(1, extract[0].target.input_index);
    try std.testing.expect(!opaqueCleanupTransition(.trusted_opaque_move_out).?.enabled);
    const relocate = memoryAccesses(.trusted_opaque_relocate).?;
    try std.testing.expectEqual(2, relocate.len);
    for (relocate, 0..) |access, ordinal| {
        try std.testing.expectEqual(ordinal, access.target.input_index);
        try std.testing.expect(access.mode == .write);
    }
    try std.testing.expect(opaqueCleanupTransition(.trusted_opaque_relocate) == null);
}

test "trusted primitive paths accept native separators without weakening identity" {
    const name = "trusted_reinterpret_reference";
    try std.testing.expect(findBundled(name, "C:\\argi\\lib\\argi\\core\\memory\\heap_allocation\\RawPointer.rg") != null);
    try std.testing.expect(findBundled(name, "/opt/argi/core/memory/heap_allocation/RawPointer.rg") != null);
    try std.testing.expect(findBundled(name, "/opt/argi/othercore/memory/heap_allocation/RawPointer.rg") == null);
    try std.testing.expect(findBundled(name, "C:\\argi\\core\\memory\\RawPointer.rg") == null);
}

test "reference identity classification excludes offsets and representation changes" {
    const graph_mod = @import("../global/graph.zig");
    const a = std.testing.allocator;
    var graph: graph_mod.GlobalSemanticGraph = .{};
    defer graph.deinit(a);
    try graph.types.appendSlice(a, &.{
        .{ .builtin = .Int32 },
        .{ .builtin = .UInt8 },
        .{ .pointer = .{ .child = @enumFromInt(0), .mutability = .read_only } },
        .{ .pointer = .{ .child = @enumFromInt(0), .mutability = .read_write } },
        .{ .pointer = .{ .child = @enumFromInt(1), .mutability = .read_only } },
        .{ .builtin = .Any },
        .{ .pointer = .{ .child = @enumFromInt(5), .mutability = .read_only } },
    });
    for ([_]graph_mod.GlobalTypeId{ @enumFromInt(2), @enumFromInt(2) }) |ty| try graph.fields.append(a, .{
        .name = .{ .start = 0, .len = 0 },
        .source = .{ .file_index = 0, .offset = 0 },
        .ty = ty,
    });
    var function = graph_mod.Function{
        .declaration = @enumFromInt(0),
        .input = .{ .start = 0, .len = 1 },
        .output = .{ .start = 1, .len = 1 },
        .safety_primitive = .reinterpret_reference,
    };
    try std.testing.expect(forwardsIdenticalReference(&graph, function));
    try std.testing.expect(preservesReferenceStorage(&graph, function));
    for ([_]primitives.SafetyPrimitive{ .reference_offset, .mutable_reference_offset, .establish_inherited_reference, .select_storage, .none }) |primitive| {
        function.safety_primitive = primitive;
        try std.testing.expect(!forwardsIdenticalReference(&graph, function));
        try std.testing.expect(!preservesReferenceStorage(&graph, function));
    }
    function.safety_primitive = .reinterpret_reference;
    graph.fields.items[1].ty = @enumFromInt(4);
    try std.testing.expect(!forwardsIdenticalReference(&graph, function));
    try std.testing.expect(!preservesReferenceStorage(&graph, function));
    function.safety_primitive = .read_reference;
    graph.fields.items[0].ty = @enumFromInt(3);
    graph.fields.items[1].ty = @enumFromInt(2);
    try std.testing.expect(!forwardsIdenticalReference(&graph, function));
    try std.testing.expect(preservesReferenceStorage(&graph, function));
    try std.testing.expectEqual(ReferenceStorage.whole, referenceStorage(&graph, function));
    function.safety_primitive = .mutable_reinterpret_reference;
    graph.fields.items[1].ty = @enumFromInt(3);
    try std.testing.expect(forwardsIdenticalReference(&graph, function));
    graph.fields.items[1].ty = @enumFromInt(6);
    try std.testing.expectEqual(ReferenceStorage.whole, referenceStorage(&graph, function));
    try std.testing.expect(preservesReferenceStorage(&graph, function));
    try std.testing.expect(!forwardsIdenticalReference(&graph, function));
    graph.fields.items[0].ty = @enumFromInt(6);
    graph.fields.items[1].ty = @enumFromInt(3);
    try std.testing.expect(!preservesReferenceStorage(&graph, function));
    function.safety_primitive = .reinterpret_reference;
    graph.fields.items[1].ty = @enumFromInt(2);
    try std.testing.expectEqual(ReferenceStorage.unknown, referenceStorage(&graph, function));
    function.output.len = 0;
    try std.testing.expect(!forwardsIdenticalReference(&graph, function));
}

test "fresh native page acquisition has no caller storage footprint" {
    try std.testing.expectEqual(@as(usize, 0), memoryAccesses(.native_allocated_storage).?.len);
    try std.testing.expect(memoryAccesses(.raw_released_storage) == null);
}

test "compositional storage establishment requires a live parent independently of receipt consumption" {
    const transfer = forPrimitive(.establish_storage);
    try std.testing.expectEqual(.fresh_storage, transfer.value);
    try std.testing.expectEqual(@as(?u32, 0), transfer.consumes_storage_input);
    try std.testing.expectEqualDeep(@as([]const safety.InputPath, &.{.{ .input_index = 4 }}), transfer.required_live_inputs);
    try std.testing.expectEqual(0, memoryAccesses(.establish_storage).?.len);
}
