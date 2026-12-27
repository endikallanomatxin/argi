//! Production boundary for the compositional safety engine.
const std = @import("std");
const Graph = @import("../global/graph.zig");
const Diagnostics = @import("../../1_base/diagnostic.zig").Diagnostics;
const reachability = @import("../global/reachability.zig");
const once = @import("../global/once_verify.zig");
const FunctionEffects = @import("function_effects.zig").FunctionEffects;
const EffectSummary = @import("effect_summary.zig").EffectSummary;
const Cancellation = @import("../../1_base/cancellation.zig").Token;

pub const Stats = struct {
    functions: usize = 0,
    alternatives: usize = 0,
};

pub const Checker = struct {
    allocator: std.mem.Allocator,
    graph: *const Graph.GlobalSemanticGraph,
    diagnostics: *Diagnostics,
    publisher: FunctionEffects.Publisher,
    cancellation: Cancellation = .{},
    stats: Stats = .{},
    annotations: @import("annotations.zig").Annotations = .{},

    pub fn init(allocator: std.mem.Allocator, diagnostics: *Diagnostics, graph: *const Graph.GlobalSemanticGraph) Checker {
        return .{
            .allocator = allocator,
            .graph = graph,
            .diagnostics = diagnostics,
            .publisher = FunctionEffects.Publisher.init(allocator, graph),
        };
    }

    pub fn deinit(self: *Checker) void {
        self.publisher.deinit();
        self.annotations.deinit(self.allocator);
    }

    pub fn reject(self: *Checker, source: @import("../primitives/schema.zig").SourceRef, reason: []const u8) error{ OutOfMemory, Reported } {
        const location = @import("../global/source_location.zig").location(self.graph, self.diagnostics, source);
        try self.diagnostics.add(location, .semantic, "compositional safety does not yet support {s}", .{reason});
        return error.Reported;
    }

    // The same published function can be reached with different grants.
    // An isolated caller supplies arbitrary data. A closed evaluation
    // supplies checked constants, including any observable decisions.
    const Entry = union(enum) {
        sequential,
        isolated,
        frozen: []const ?bool,
    };

    pub fn analyzeEvaluation(self: *Checker, root: Graph.GlobalFunctionId, decisions: []const ?bool) !void {
        if (decisions.len != self.graph.function(root).input.len) return error.InvalidInterface;
        try self.analyzeUnit(&.{root}, .{ .frozen = decisions });
    }

    fn analyzeUnit(self: *Checker, roots: []const Graph.GlobalFunctionId, execution: Entry) !void {
        self.publisher.annotations = &self.annotations;
        defer self.publisher.annotations = null;
        var repeated = try std.DynamicBitSetUnmanaged.initEmpty(self.allocator, self.graph.nodes.items.len);
        defer repeated.deinit(self.allocator);
        var unit = try reachability.dependencyUnitWithUses(self.allocator, self.graph, roots, &repeated);
        defer unit.deinit();

        // A verified handoff discharges one address use. An independent
        // address of the same function still needs arbitrary-entry checks.
        const Uses = struct { addresses: usize = 0, handoffs: usize = 0 };
        var callbacks: std.AutoArrayHashMapUnmanaged(Graph.GlobalFunctionId, Uses) = .empty;
        defer callbacks.deinit(self.allocator);
        var nodes = unit.nodes.keyIterator();
        while (nodes.next()) |site| {
            const node = self.graph.node(site.*);
            if (node.content == .function_call and node.content.function_call.callee_value == null and
                self.graph.function(node.content.function_call.callee).safety_primitive == .execution_lend)
            {
                const address = try self.checkLend(site.*);
                const input = node.content.function_call.input;
                // Both edges must be exclusive. A shared argument record
                // could expose the address even if the leaf has one use.
                if (repeated.isSet(@intFromEnum(input)) or repeated.isSet(@intFromEnum(address))) continue;
                const operand = self.graph.node(address).content;
                if (operand != .function_address) continue;
                const entry = try callbacks.getOrPutValue(self.allocator, operand.function_address, .{});
                entry.value_ptr.handoffs += 1;
                continue;
            }
            if (node.content != .function_address) continue;
            const prototype = once.isolatedPrototype(self.graph, node.ty) orelse return self.reject(node.source, "this callback type");
            if (self.graph.function(prototype).declared_access != null)
                return self.reject(node.source, "this callback contract");
            const entry = try callbacks.getOrPutValue(self.allocator, node.content.function_address, .{});
            if (entry.value_ptr.addresses == 0) try once.verifyCallback(self.allocator, self.graph, self.diagnostics, site.*);
            entry.value_ptr.addresses += 1;
        }
        var functions = unit.values.keyIterator();
        while (functions.next()) |id| {
            const function = self.graph.function(id.*);
            if ((function.flags.is_c_abi and function.flags.has_declared_body and !callbacks.contains(id.*)) or
                function.flags.is_c_function_pointer or function.flags.is_isolated_callback or function.flags.is_comptime_host_entry)
                return self.reject(self.graph.declaration(function.declaration).source, "external or isolated execution boundaries");
        }
        for (callbacks.keys(), callbacks.values()) |id, uses| {
            const function = self.graph.function(id);
            if (uses.addresses == 0 or uses.handoffs > uses.addresses) return error.InvalidInterface;
            if (uses.handoffs != uses.addresses or function.flags.is_c_export or function.foreign_symbol != null)
                try self.checkEntries(&.{id}, .isolated, &unit);
        }
        try self.checkEntries(roots, execution, &unit);
    }

    fn infer(self: *Checker, id: Graph.GlobalFunctionId) !*const FunctionEffects {
        return self.publisher.inferFlow(id) catch |err| {
            const failure: FunctionEffects.Publisher.LoweringFailure = self.publisher.failure orelse .{ .function = id };
            const failed = self.graph.function(failure.function);
            const failure_source = if (failure.site) |site|
                self.graph.node(site).source
            else
                self.graph.declaration(failed.declaration).source;
            if (err == error.PartialWitnessUpdate) {
                const location = @import("../global/source_location.zig").location(self.graph, self.diagnostics, failure_source);
                try self.diagnostics.add(location, .semantic, "cannot replace part of an execution witness or take its address. Move the whole value instead", .{});
                return error.Reported;
            }
            if (err == error.ConflictingReceiptBindings) {
                const location = @import("../global/source_location.zig").location(self.graph, self.diagnostics, failure_source);
                try self.diagnostics.add(location, .semantic, "cannot bind one receipt to multiple linear inputs", .{});
                return error.Reported;
            }
            if (err == error.UnpublishedStorageIdentity) {
                const location = @import("../global/source_location.zig").location(self.graph, self.diagnostics, failure_source);
                try self.diagnostics.add(location, .semantic, "observation depends on storage that cannot escape this function", .{});
                return error.Reported;
            }
            if (err == error.UninitializedLocalValue) {
                const location = @import("../global/source_location.zig").location(self.graph, self.diagnostics, failure_source);
                try self.diagnostics.add(location, .semantic, "compositional safety cannot prove that a local value is initialized", .{});
                return error.Reported;
            }
            if (err == error.OutstandingCustody) {
                const location = @import("../global/source_location.zig").location(self.graph, self.diagnostics, failure_source);
                try self.diagnostics.add(location, .semantic, "storage may still have outstanding destruction obligations at this boundary", .{});
                return error.Reported;
            }
            if (err == error.VirtualReferentNotProven) {
                const location = @import("../global/source_location.zig").location(self.graph, self.diagnostics, failure_source);
                try self.diagnostics.add(location, .semantic, "Virtual implementation cannot prove refers_to for the returned observation", .{});
                return error.Reported;
            }
            if (err == error.VirtualDependencyNotProven) {
                const location = @import("../global/source_location.zig").location(self.graph, self.diagnostics, failure_source);
                try self.diagnostics.add(location, .semantic, "Virtual implementation returns a dependency outside the declared output contract", .{});
                return error.Reported;
            }
            if (err == error.VirtualRelocationNotProven) {
                const location = @import("../global/source_location.zig").location(self.graph, self.diagnostics, failure_source);
                try self.diagnostics.add(location, .semantic, "Virtual implementation cannot prove relocates(destination, source)", .{});
                return error.Reported;
            }
            if (err == error.VirtualAccessNotProven) {
                const location = @import("../global/source_location.zig").location(self.graph, self.diagnostics, failure_source);
                try self.diagnostics.add(location, .semantic, "Virtual implementation cannot prove its declared access bounds", .{});
                return error.Reported;
            }
            if (err == error.VirtualInputNotPreserved) {
                const location = @import("../global/source_location.zig").location(self.graph, self.diagnostics, failure_source);
                try self.diagnostics.add(location, .semantic, "Virtual implementation does not preserve input storage as required by the contract", .{});
                return error.Reported;
            }
            if (err == error.VirtualCompletionNotProven) {
                const location = @import("../global/source_location.zig").location(self.graph, self.diagnostics, failure_source);
                try self.diagnostics.add(location, .semantic, "Virtual implementation cannot prove completes_execution returns the grants for this input", .{});
                return error.Reported;
            }
            if (err == error.VirtualExecutionNotProven) {
                const location = @import("../global/source_location.zig").location(self.graph, self.diagnostics, failure_source);
                try self.diagnostics.add(location, .semantic, "Virtual implementation cannot prove carries_execution moves the input receipts to the declared result", .{});
                return error.Reported;
            }
            if (err == error.VirtualTransferNotProven) {
                const location = @import("../global/source_location.zig").location(self.graph, self.diagnostics, failure_source);
                try self.diagnostics.add(location, .semantic, "Virtual implementation cannot prove transfers(output, input) preserves the input owner and its dependencies", .{});
                return error.Reported;
            }
            if (err == error.VirtualAcquisitionUndeclared) {
                const location = @import("../global/source_location.zig").location(self.graph, self.diagnostics, failure_source);
                try self.diagnostics.add(location, .semantic, "returning a fresh acquisition receipt through Virtual requires acquires(output) on the selected outcome", .{});
                return error.Reported;
            }
            if (err == error.VirtualAcquisitionNotProven) {
                const location = @import("../global/source_location.zig").location(self.graph, self.diagnostics, failure_source);
                try self.diagnostics.add(location, .semantic, "Virtual implementation must prove acquires(output) returns one fresh acquisition receipt on the declared outcome", .{});
                return error.Reported;
            }
            if (err == error.VirtualOwnershipNotProven) {
                const location = @import("../global/source_location.zig").location(self.graph, self.diagnostics, failure_source);
                try self.diagnostics.add(location, .semantic, "Virtual implementation does not prove the declared output ownership", .{});
                return error.Reported;
            }
            const reason = FunctionEffects.unsupportedFlow(err) orelse return err;
            return self.reject(failure_source, switch (reason) {
                error.UnsupportedBody => "the effects in this function body",
                error.UnsupportedSharing => "this concurrent storage transition",
                error.UnsupportedExecution => "worker input without a verified execution handoff",
                error.UnsupportedCleanup => "the reachable cleanup effects",
                error.UnsupportedReplacement => "this replacement destination or cleanup plan",
                error.UnsupportedVirtual => "this Virtual dispatch or contract",
                error.UnsupportedForeign => "this foreign signature or access contract",
                error.UnsupportedAcquisition => "transport of native storage acquisition receipts",
                error.UnsupportedStorageEstablishment => "establishing storage through this primitive",
                error.UnsupportedOpaquePayload => "transferring values with custody or dependencies through opaque storage",
                error.UnsupportedProjection => "this projected storage access",
                error.UnsupportedInheritedAccess => "access through a lifetime dependency without a distinct storage target",
                error.UnsupportedResultType => "this function's result type",
                error.RecursiveEffect => "recursive function effects",
            });
        };
    }

    // Validate the typed interface before erasure. Matching a callback does
    // not discharge its receipt, captured grants or lifetime obligations.
    fn checkLend(self: *Checker, site: Graph.GlobalNodeId) !Graph.GlobalNodeId {
        const graph = self.graph;
        const node = graph.node(site);
        const call = node.content.function_call;
        const types = @import("../global/types.zig");
        const fields = graph.function(call.callee).input;
        const args = try FunctionEffects.Publisher.selectedCallArguments(graph, call.input, fields);
        if (args.len != 2) return error.InvalidInterface;
        const target = FunctionEffects.Publisher.workerTarget(graph, args[1].value) catch
            return self.reject(node.source, "an unresolved or retargetable worker entry");
        const publication = try self.infer(target);
        const worker = publication.worker orelse
            return self.reject(node.source, "a worker without a typed input buffer");
        const input = graph.resolvedSemanticType(graph.fields.items[fields.start].ty) orelse return error.InvalidInterface;
        if (input != .pointer) return error.InvalidInterface;
        const output = for (graph.generic_function_instances.items) |instance| {
            if (instance.function != call.callee) continue;
            if (instance.arguments.len != 2) return error.InvalidInterface;
            const arg = graph.generic_arguments.items[instance.arguments.start + 1].value;
            if (arg != .type) return error.InvalidInterface;
            break arg.type;
        } else return error.InvalidInterface;
        if (!types.equal(graph, input.pointer.child, worker.input) or worker.output == null or
            !types.equal(graph, output, worker.output.?))
        {
            const location = @import("../global/source_location.zig").location(graph, self.diagnostics, node.source);
            try self.diagnostics.add(location, .semantic, "worker buffer types do not match the execution handoff", .{});
            return error.Reported;
        }
        const lend = try self.infer(call.callee);
        const obligation = self.publisher.checkWorker(lend, publication, null) catch |err| switch (err) {
            error.UnsupportedExecution => return self.reject(node.source, "these worker handoff obligations"),
            else => return err,
        };
        if (obligation) |failure| {
            const source = if (failure.operation orelse failure.call) |operation| graph.node(operation).source else node.source;
            const location = @import("../global/source_location.zig").location(graph, self.diagnostics, source);
            const message = switch (failure.step) {
                FunctionEffects.DiagnosticSite.read_occupancy_step => "execution handoff does not establish initialization for this worker read",
                FunctionEffects.DiagnosticSite.output_required_step => "worker can return without initializing its output",
                FunctionEffects.DiagnosticSite.output_vacancy_step => "worker cannot prove its output is vacant before publication",
                else => "execution handoff cannot discharge this worker safety obligation",
            };
            try self.diagnostics.add(location, .semantic, "{s}", .{message});
            return error.Reported;
        }
        return args[1].value;
    }

    // The CLI normally prints one message per file. Use source order,
    // with a stable tie break for distinct failures at the same access.
    const Diagnostic = @import("../../1_base/diagnostic.zig").Diagnostic;
    fn before(_: void, a: Diagnostic, b: Diagnostic) bool {
        if (a.loc.file != b.loc.file) return @intFromEnum(a.loc.file) < @intFromEnum(b.loc.file);
        if (a.loc.offset != b.loc.offset) return a.loc.offset < b.loc.offset;
        return std.mem.lessThan(u8, a.msg, b.msg);
    }

    fn checkEntries(self: *Checker, roots: []const Graph.GlobalFunctionId, execution: Entry, unit: *const reachability.FunctionSet) !void {
        for (roots) |id| {
            try self.cancellation.check();
            const function = self.graph.function(id);
            const source = self.graph.declaration(function.declaration).source;
            if (function.safety_primitive != .none or function.flags.is_c_abi != (execution == .isolated))
                return self.reject(source, "primitive entries or incompatible execution boundaries");
            // A publication can elide an unused parameter. Check its type
            // before permitting arbitrary data from outside the unit.
            if (execution == .sequential) {
                for (self.graph.fields.items[function.input.start..][0..function.input.len]) |field| {
                    if (!@import("value_shape.zig").isPlainExecutionStorage(self.graph, field.ty))
                        return self.reject(source, "external entry arguments with storage requirements");
                }
            }
            const publication = try self.infer(id);
            if (publication.channel != null) return self.reject(source, "an open opaque domain at an execution boundary");
            if (publication.worker != null) return self.reject(source, "worker input without a verified execution handoff");
            const substitution = if (execution == .frozen and publication.inputs.len != 0)
                try self.allocator.alloc(u32, publication.inputs.len + publication.outputs.len)
            else
                null;
            defer if (substitution) |slots| self.allocator.free(slots);
            for (publication.inputs, 0..) |port, i| {
                if (!port.property.kind.isControl())
                    return self.reject(source, "storage requirements at this execution boundary");
                if (substitution) |slots| {
                    if (port.property.kind != .control or port.projections.len != 0 or port.property.region >= execution.frozen.len)
                        return self.reject(source, "projected decisions at a compile-time entry");
                    const value = execution.frozen[port.property.region] orelse return error.InvalidInterface;
                    slots[i] = EffectSummary.literalControlBinding(value);
                }
            }
            if (substitution) |slots| for (publication.inputs.len..slots.len) |i| {
                slots[i] = @intCast(i);
            };
            // Instantiation removes impossible checks before examining
            // grants, including checks before a path without a normal exit.
            // Only a sequential entry has ambient module authority.
            // Alternatives have no semantic order. Report the first failure
            // on each path, deduplicated at the operation that failed.
            // A different grouping of outcomes must not hide a violation.
            const start = self.diagnostics.list.items.len;
            const Failure = struct { operation: ?Graph.GlobalNodeId, step: u32, worker: bool };
            var reported: std.AutoHashMapUnmanaged(Failure, void) = .empty;
            defer reported.deinit(self.allocator);
            for (publication.effects.effects.items) |*published| {
                var bound = if (substitution) |slots| try published.rebind(self.allocator, published.ports, slots) else null;
                defer if (bound) |*owned| owned.deinit(self.allocator);
                const effect = if (bound) |*owned| owned else published;
                for (effect.checks.items) |check| {
                    if (effect.ambientRequirement(check)) |requirement| {
                        if (requirement == .erased_dispatch) {
                            const call = requirement.erased_dispatch;
                            self.publisher.checkErasedDispatch(call, unit) catch |err| switch (err) {
                                error.UnsupportedVirtual, error.VirtualAccessNotProven => {
                                    const dispatch = self.graph.virtual_calls.items[@intFromEnum(call)];
                                    return self.reject(self.graph.node(dispatch.handle).source, "the hidden requirements of this Virtual implementation");
                                },
                                else => return err,
                            };
                            continue;
                        }
                        const permission = requirement.module_access;
                        if (execution == .sequential) continue;
                        const global = self.graph.binding(@enumFromInt(permission.region));
                        const location = @import("../global/source_location.zig").location(self.graph, self.diagnostics, source);
                        if (execution == .frozen) {
                            try self.diagnostics.add(location, .semantic, "#run cannot access mutable runtime global storage '{s}'", .{self.graph.text(global.name)});
                            return error.Reported;
                        }
                        try self.diagnostics.add(location, .semantic, "isolated callback cannot {s} mutable global storage '{s}'", .{
                            if (permission.kind == .authority) @as([]const u8, "write") else "read",
                            self.graph.text(global.name),
                        });
                        return error.Reported;
                    }
                    if (check.origin) |diagnostic| {
                        const site = publication.diagnostic_sites[@intFromEnum(diagnostic)];
                        const failure = site.operation orelse site.call;
                        const worker = effect.deniedByWorker(check);
                        if ((try reported.getOrPut(self.allocator, .{
                            .operation = failure,
                            .step = site.step,
                            .worker = worker,
                        })).found_existing) break;
                        const location = @import("../global/source_location.zig").location(self.graph, self.diagnostics, if (failure) |node| self.graph.node(node).source else source);
                        switch (site.step) {
                            FunctionEffects.DiagnosticSite.initialization_step => {
                                const write = self.graph.node(site.operation orelse return error.InvalidInterface).content;
                                const binding = self.graph.binding(write.assignment.binding);
                                try self.diagnostics.add(location, .semantic, "binding '{s}' is constant and cannot be reassigned after initialization", .{self.graph.text(binding.name)});
                            },
                            FunctionEffects.DiagnosticSite.output_vacancy_step => try self.diagnostics.add(location, .semantic, "task output is already initialized", .{}),
                            FunctionEffects.DiagnosticSite.output_required_step => try self.diagnostics.add(location, .semantic, "worker returns without initializing its output", .{}),
                            FunctionEffects.DiagnosticSite.domain_required_step => try self.diagnostics.add(location, .semantic, "opaque storage requires a live domain owner", .{}),
                            FunctionEffects.DiagnosticSite.member_balance_step => try self.diagnostics.add(location, .semantic, "compositional safety requires a consistent opaque transfer on normal returns, with extraction before insertion", .{}),
                            FunctionEffects.DiagnosticSite.member_capacity_step => try self.diagnostics.add(location, .semantic, "compositional safety does not yet support this growing opaque owner population", .{}),
                            FunctionEffects.DiagnosticSite.member_domain_step => try self.diagnostics.add(location, .semantic, "opaque transfer requires a matching domain, backing and lifetime bound", .{}),
                            FunctionEffects.DiagnosticSite.member_occupied_step => try self.diagnostics.add(location, .semantic, "opaque storage still owns a live value", .{}),
                            FunctionEffects.DiagnosticSite.member_required_step => try self.diagnostics.add(location, .semantic, "opaque storage has no retained owner to extract", .{}),
                            FunctionEffects.DiagnosticSite.member_retained_step => try self.diagnostics.add(location, .semantic, "opaque storage must be drained and marked empty before this effect", .{}),
                            FunctionEffects.DiagnosticSite.slot_required_step => try self.diagnostics.add(location, .semantic, "opaque transfer requires an available slot selection", .{}),
                            FunctionEffects.DiagnosticSite.receipt_required_step => try self.diagnostics.add(location, .semantic, "operation requires an available storage acquisition receipt", .{}),
                            FunctionEffects.DiagnosticSite.result_vacancy_step => try self.diagnostics.add(location, .semantic, "cannot overwrite an outstanding owner or receipt with a result", .{}),
                            FunctionEffects.DiagnosticSite.result_required_step => try self.diagnostics.add(location, .semantic, "cannot return a partially initialized result", .{}),
                            FunctionEffects.DiagnosticSite.receipt_vacancy_step => try self.diagnostics.add(location, .semantic, "cannot overwrite an outstanding receipt", .{}),
                            @import("relocation_semantics.zig").source_occupancy_step => try self.diagnostics.add(location, .semantic, "relocate source is not fully initialized", .{}),
                            @import("relocation_semantics.zig").destination_occupancy_step => try self.diagnostics.add(location, .semantic, "relocate destination is initialized", .{}),
                            FunctionEffects.DiagnosticSite.execution_expiry_step => try self.diagnostics.add(location, .semantic, "storage cannot expire while an execution still borrows it", .{}),
                            FunctionEffects.DiagnosticSite.execution_disposal_step => try self.diagnostics.add(location, .semantic, "implicitly dropping an execution witness leaves its loan outstanding. Complete it before destroying its owner", .{}),
                            FunctionEffects.DiagnosticSite.execution_required_step => try self.diagnostics.add(location, .semantic, "execution requires a matching live witness and storage authority", .{}),
                            FunctionEffects.DiagnosticSite.execution_separation_step => try self.diagnostics.add(location, .semantic, "execution operands alias the same storage grant. A writer needs independent access", .{}),
                            FunctionEffects.DiagnosticSite.separation_step => try self.diagnostics.add(location, .semantic, "operands alias the same storage", .{}),
                            FunctionEffects.DiagnosticSite.destroy_occupancy_step => try self.diagnostics.add(location, .semantic, "cannot destroy a value in an empty slot", .{}),
                            FunctionEffects.DiagnosticSite.cleanup_retirement_step => try self.diagnostics.add(location, .semantic, "cleanup could not account for the storage's destruction obligation", .{}),
                            FunctionEffects.DiagnosticSite.move_occupancy_step => try self.diagnostics.add(location, .semantic, "cannot move a value from an empty slot", .{}),
                            FunctionEffects.DiagnosticSite.read_generation_step, FunctionEffects.DiagnosticSite.write_generation_step => try self.diagnostics.add(location, .semantic, "reference observes an expired storage generation", .{}),
                            FunctionEffects.DiagnosticSite.read_backing_step, FunctionEffects.DiagnosticSite.write_backing_step => try self.diagnostics.add(location, .semantic, "reference requires live backing storage", .{}),
                            FunctionEffects.DiagnosticSite.shared_access_step => try self.diagnostics.add(location, .semantic, "ordinary access overlaps concurrently shared storage", .{}),
                            FunctionEffects.DiagnosticSite.recovery_step => try self.diagnostics.add(location, .semantic, "recovery requires concurrently shared storage", .{}),
                            FunctionEffects.DiagnosticSite.read_authority_step => if (worker)
                                try self.diagnostics.add(location, .semantic, "reference does not have authority to read this storage because the read access overlaps an active write loan to a pending execution", .{})
                            else
                                try self.diagnostics.add(location, .semantic, "reference does not have authority to read this storage", .{}),
                            FunctionEffects.DiagnosticSite.write_authority_step => if (worker)
                                try self.diagnostics.add(location, .semantic, "reference does not have authority to write this storage during a pending execution", .{})
                            else
                                try self.diagnostics.add(location, .semantic, "reference does not have authority to write this storage", .{}),
                            FunctionEffects.DiagnosticSite.read_occupancy_step => try self.diagnostics.add(location, .semantic, "cannot read an uninitialized value", .{}),
                            FunctionEffects.DiagnosticSite.write_occupancy_step => try self.diagnostics.add(location, .semantic, "cannot write a field or element of an uninitialized value", .{}),
                            else => try self.diagnostics.add(location, .semantic, "compositional safety could not discharge obligation {d}", .{site.step}),
                        }
                        break;
                    }
                    if (execution != .frozen and effect.isEntryDecision(check, publication.inputs.len)) continue;
                    return self.reject(source, "unresolved control conditions at this entry");
                }
            }
            if (reported.count() != 0) {
                std.mem.sortUnstable(Diagnostic, self.diagnostics.list.items[start..], {}, before);
                return error.Reported;
            }
            self.stats.functions += 1;
            self.stats.alternatives += publication.effects.effects.items.len;
        }
    }

    pub fn analyzeProgram(self: *Checker, selection: ?[]const u8, unit: ?*const reachability.FunctionSet) !void {
        var candidates = try reachability.executionRoots(self.allocator, self.graph, selection);
        defer candidates.deinit();
        var roots: std.ArrayList(Graph.GlobalFunctionId) = .empty;
        defer roots.deinit(self.allocator);
        for (self.graph.functions.items, 0..) |function, index| {
            const id: Graph.GlobalFunctionId = @enumFromInt(index);
            if (unit) |selected| if (!selected.contains(id)) continue;
            const name = self.graph.text(self.graph.declaration(function.declaration).name);
            const named_entry = if (selection) |wanted|
                function.flags.is_test and std.mem.eql(u8, name, wanted)
            else
                !function.flags.is_test and std.mem.eql(u8, name, "main");
            const candidate = candidates.contains(id) and named_entry;
            if (candidate or function.flags.is_entry or function.flags.is_c_export)
                try roots.append(self.allocator, id);
        }
        if (roots.items.len == 0) {
            for (self.graph.functions.items, 0..) |function, index| {
                const id: Graph.GlobalFunctionId = @enumFromInt(index);
                if (unit) |selected| if (!selected.contains(id)) continue;
                if (function.body != null and function.safety_primitive == .none)
                    try roots.append(self.allocator, id);
            }
        }
        try self.analyzeUnit(roots.items, .sequential);
    }
};
