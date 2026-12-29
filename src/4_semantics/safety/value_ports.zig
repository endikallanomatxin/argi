//! A typed path names a component of a value. Its place may be
//! resolved only after a caller has selected a storage identity.
const std = @import("std");
const Property = @import("effect_instruction.zig").Property;
const Projection = @import("place.zig").Projection;
const Graph = @import("../global/graph.zig");
const GlobalBindingId = Graph.GlobalBindingId;
const shape = @import("value_shape.zig");

/// Only a declared role can open an erased receiver. The leaf type
/// is shared by conformance, call binding and capture-free projection.
pub fn declaredType(graph: *const Graph.GlobalSemanticGraph, port: ValuePort(GlobalBindingId)) !Graph.GlobalTypeId {
    return projectedType(graph, port.binding, port.projections, port.receiver_role);
}

pub fn projectedType(graph: *const Graph.GlobalSemanticGraph, binding: GlobalBindingId, path: []const Projection, receiver: ?Graph.GlobalTypeId) !Graph.GlobalTypeId {
    var ty = graph.binding(binding).ty;
    var role = receiver;
    for (path) |step| {
        if (step == .dereference and shape.describe(graph, ty) == .virtual) {
            ty = role orelse return error.UnsupportedVirtual;
            role = null;
        } else ty = shape.projectedType(graph, ty, step) orelse return error.UnsupportedProjection;
    }
    return ty;
}

pub fn sameProjectionPath(left: []const Projection, right: []const Projection) bool {
    if (left.len != right.len) return false;
    for (left, right) |a, b| if (!a.eql(b)) return false;
    return true;
}

const types = @import("../global/types.zig");
const Binding = @import("../primitives/schema.zig").ReceiverCapture;

/// Only records the projection fixed at erasure. No callee, observed
/// value, permission or result is selected by this index.
pub const CaptureIndex = struct {
    const Key = struct { contract: Graph.GlobalTypeId, record: u32, role: u32 };
    const Context = struct {
        graph: *const Graph.GlobalSemanticGraph,

        pub fn hash(_: Context, key: Key) u64 {
            // Different instantiations can share the model and the record.
            // Compare all associated arguments, even for relocated type IDs.
            return std.hash.Wyhash.hash(0, std.mem.asBytes(&[2]u32{ key.record, key.role }));
        }

        pub fn eql(ctx: Context, a: Key, b: Key) bool {
            return a.record == b.record and a.role == b.role and types.equal(ctx.graph, a.contract, b.contract);
        }
    };
    projections: std.HashMapUnmanaged(Key, u32, Context, 80) = .empty,

    pub fn deinit(self: *CaptureIndex, allocator: std.mem.Allocator) void {
        self.projections.deinit(allocator);
    }

    pub fn init(allocator: std.mem.Allocator, graph: *const Graph.GlobalSemanticGraph) !CaptureIndex {
        var index: CaptureIndex = .{};
        errdefer index.deinit(allocator);
        for (graph.virtualizes.items) |descriptor| {
            if (descriptor.captures.len == 0) continue;
            const record = types.fields(graph, descriptor.concrete_type) orelse return error.InvalidInterface;
            const handle = graph.semanticType(descriptor.virtual_type);
            if (handle != .virtual) return error.InvalidInterface;
            for (descriptor.captures) |binding| {
                const entry = try index.projections.getOrPutContext(allocator, .{
                    .contract = handle.virtual,
                    .record = record.start,
                    .role = binding.role,
                }, .{ .graph = graph });
                if (entry.found_existing and entry.value_ptr.* != binding.field) return error.UnsupportedVirtualRole;
                entry.value_ptr.* = binding.field;
            }
        }
        return index;
    }
};

/// The model names the role. Its binding selects a slot, never the
/// referent or the version currently held in that slot.
pub const Capture = struct {
    const Port = ValuePort(GlobalBindingId);
    graph: *const Graph.GlobalSemanticGraph,
    receiver: Graph.GlobalTypeId,
    fields: []const Projection,
    suffix: []const Projection = &.{},
    terminal: ?Graph.GlobalTypeId = null,
    contract: ?Graph.GlobalTypeId = null,
    mapping: union(enum) {
        proof: []const Binding,
        region: []const Binding,
        dispatch: *const CaptureIndex,
    } = .{ .proof = &.{} },

    /// Only the receiver is erased. Beyond its first reference, normal
    /// typed projections resume. Keep that boundary through wrappers.
    pub fn role(graph: *const Graph.GlobalSemanticGraph, port: Port, inputs: []const Port) ?Capture {
        const path = port.projections;
        var ty = graph.binding(port.binding).ty;
        for (path, 0..) |step, i| {
            const carrier = shape.describe(graph, ty);
            const erased = step == .dereference and carrier == .virtual;
            ty = if (erased) port.receiver_role orelse return null else shape.projectedType(graph, ty, step) orelse return null;
            if (step != .dereference or (port.receiver_role != null and !erased)) continue;
            const start = i + 1;
            var end = start;
            while (end < path.len and path[end] == .field) end += 1;
            if (end == start) return null;
            const outer = projectedType(graph, port.binding, path[0..end], port.receiver_role) catch return null;
            if (shape.describe(graph, outer) != .reference) return null;
            const terminal = if (end < path.len)
                port
            else if (terminalIndex(port, inputs)) |index|
                inputs[index]
            else
                null;
            return .{
                .graph = graph,
                .receiver = ty,
                .contract = if (erased) carrier.virtual else null,
                .fields = path[start..end],
                .suffix = path[end..],
                .terminal = if (terminal) |target| declaredType(graph, target) catch null else null,
            };
        }
        return null;
    }

    // A reference to a different plain type is never a substitute.
    // The outer observation can bind directly only to the same typed
    // grant that the nested load would require.
    pub fn terminalIndex(root: Port, inputs: []const Port) ?u32 {
        var terminal: ?u32 = null;
        for (inputs, 0..) |input, index| {
            if (input.binding != root.binding or input.property.kind != .generation) continue;
            const rest = input.relativeTo(root.projections) orelse continue;
            if (rest.len == 0) continue;
            if (terminal != null or rest.len < 2 or rest[0] != .dereference) return null;
            for (rest[1..]) |step| if (step != .field) return null;
            terminal = @intCast(index);
        }
        return terminal;
    }

    fn onlyRole(graph: *const Graph.GlobalSemanticGraph, record: Graph.FieldRange, selected: u32) bool {
        for (graph.fields.items[record.start..][0..record.len], 0..) |field, i| {
            if (i != selected and !shape.isPlainValue(graph, field.ty)) return false;
        }
        return true;
    }

    fn corresponds(self: Capture, model: Graph.GlobalTypeId, role_index: u32, actual: Graph.GlobalTypeId, field: u32) bool {
        const public = types.fields(self.graph, model) orelse return false;
        const private = types.fields(self.graph, actual) orelse return false;
        const id = public.start + role_index;
        switch (self.mapping) {
            .proof, .region => |bindings| for (bindings) |binding| {
                if (binding.role == id) return binding.field == field;
            },
            .dispatch => |index| {
                const key: CaptureIndex.Key = .{ .contract = self.contract orelse return false, .record = private.start, .role = id };
                if (index.projections.getContext(key, .{ .graph = self.graph })) |bound| return bound == field;
            },
        }
        // A singleton has only one possible binding. Inspect the complete
        // types before publication can discard an unused observation.
        return onlyRole(self.graph, public, role_index) and onlyRole(self.graph, private, field);
    }

    pub fn matches(self: Capture, port: Port, prefix: usize) bool {
        return self.match(port, prefix, .exact);
    }

    pub fn accepts(self: Capture, port: Port, prefix: usize, direct: bool) bool {
        if (direct) return self.suffix.len != 0 and self.match(port, prefix, .direct);
        if (port.projections.len != prefix + self.fields.len + self.suffix.len or
            !sameProjectionPath(port.projections[prefix + self.fields.len ..], self.suffix)) return false;
        var outer = port;
        outer.projections = port.projections[0 .. prefix + self.fields.len];
        return self.matches(outer, prefix);
    }

    fn match(self: Capture, port: Port, prefix: usize, mode: enum { exact, direct }) bool {
        if (port.projections.len != prefix + self.fields.len) return false;
        var base = port;
        base.projections = port.projections[0..prefix];
        const target = declaredType(self.graph, base) catch return false;
        const path = port.projections[prefix..];
        // Forwarding between public boundaries preserves the public path.
        // Apply the declaration exactly once, at the concrete receiver.
        if (port.receiver_role != null and prefix != 0 and base.projections[prefix - 1] == .dereference) {
            const parent = projectedType(self.graph, base.binding, base.projections[0 .. prefix - 1], base.receiver_role) catch return false;
            const handle = shape.describe(self.graph, parent);
            if (handle == .virtual)
                return mode == .exact and types.equal(self.graph, self.contract orelse return false, handle.virtual) and
                    types.equal(self.graph, self.receiver, target) and sameProjectionPath(self.fields, path);
        }
        var actual = if (self.mapping == .region) self.receiver else target;
        var model = if (self.mapping == .region) target else self.receiver;
        const roles = if (self.mapping == .region) path else self.fields;
        const fields = if (self.mapping == .region) self.fields else path;
        for (roles, fields) |a, b| {
            if (a != .field or b != .field) return false;
            const expected = shape.projectedType(self.graph, model, a) orelse return false;
            const supplied = shape.projectedType(self.graph, actual, b) orelse return false;
            if (!self.corresponds(model, a.field, actual, b.field)) return false;
            model = expected;
            actual = supplied;
        }
        if (mode == .exact) return types.equal(self.graph, model, actual);
        const expected = shape.describe(self.graph, model);
        const supplied = shape.describe(self.graph, actual);
        if (expected != .reference or supplied != .reference or expected.reference.mutability == .concurrent or
            expected.reference.mutability != supplied.reference.mutability) return false;
        if (!shape.isPlainValue(self.graph, supplied.reference.child)) return false;
        return types.equal(self.graph, self.terminal orelse return false, actual);
    }
};

// A region declaration belongs to the provider. When checking
// effects_like, compare it in the same typed capture coordinates
// as refinement and dispatch. Physical field numbers stay private.
pub const ContractRegions = struct {
    const Domain = @import("../primitives/schema.zig").StorageDomainMapping;
    const MethodContract = @import("../primitives/schema.zig").MethodSafetyContract;
    const Port = ValuePort(GlobalBindingId);

    graph: *const Graph.GlobalSemanticGraph,
    mappings: []const Domain,
    captures: []const Binding = &.{},
    model: ?struct { input: u32, provider: Graph.GlobalTypeId } = null,

    const Target = union(enum) {
        direct: []const Projection,
        capture: Capture,

        pub fn matches(target: Target, port: Port) bool {
            return switch (target) {
                .direct => |path| sameProjectionPath(port.projections, path),
                .capture => |role| port.projections.len != 0 and port.projections[0] == .dereference and role.matches(port, 1),
            };
        }
    };

    pub fn paths(self: ContractRegions, selected: ?u32) ![]const Domain.Path {
        const index = selected orelse return &.{.{ .fields = &.{} }};
        for (self.mappings) |domain| {
            if (domain.domain_index == index and domain.paths.len != 0) return domain.paths;
        }
        return error.UnsupportedVirtual;
    }

    // An input reference names its referent at the empty path. A
    // reference field names its referent at the field path. Resolve
    // both declaration spellings once, independently of which ports
    // survived reduction. Intermediate loads need their own evidence.
    pub fn referenceTarget(
        self: ContractRegions,
        allocator: std.mem.Allocator,
        input: u32,
        binding: GlobalBindingId,
        path: Domain.Path,
        direct: []const MethodContract.AccessProjection,
        write: bool,
        steps: *std.ArrayList(Projection),
    ) !Target {
        steps.clearRetainingCapacity();
        if (path.nested_domain != null) return error.UnsupportedVirtual;
        if (direct.len != 0 and (direct.len < 2 or direct[direct.len - 1] != .dereference))
            return error.UnsupportedVirtual;
        const count = if (direct.len == 0) path.fields.len else direct.len - 1;
        const model = if (path.fields.len == 0) null else self.model;
        if (model) |role| if (input != role.input) return error.UnsupportedVirtual;
        var target = if (model) |role| role.provider else self.graph.binding(binding).ty;
        if (count != 0 and shape.describe(self.graph, target) == .reference) {
            try steps.append(allocator, .dereference);
            target = shape.projectedType(self.graph, target, .dereference) orelse return error.UnsupportedVirtual;
        }
        for (0..count) |i| {
            const field = if (direct.len == 0) path.fields[i] else switch (direct[i]) {
                .field => |index| index,
                .dereference => return error.UnsupportedVirtual,
            };
            const step = Projection{ .field = field };
            target = shape.projectedType(self.graph, target, step) orelse return error.UnsupportedVirtual;
            try steps.append(allocator, step);
        }
        const leaf = shape.describe(self.graph, target);
        if (leaf != .reference) return error.UnsupportedVirtual;
        if (write and leaf.reference.mutability != .read_write) return error.ContractAccessNotProven;
        if (model) |role| {
            const provider = shape.describe(self.graph, role.provider);
            if (provider != .reference) return error.UnsupportedVirtual;
            return .{ .capture = .{ .graph = self.graph, .receiver = provider.reference.child, .fields = steps.items[1..], .mapping = .{ .region = self.captures } } };
        }
        return .{ .direct = steps.items };
    }
};

// A payload shares custody with its choice. A field within that
// payload has its own obligation and keeps the variant in its path.
pub fn custodyPath(path: []const Projection) []const Projection {
    var end = path.len;
    while (end != 0 and path[end - 1] == .variant) end -= 1;
    return path[0..end];
}

// A name and an expression have the same value layout. Neither key
// identifies the observed resource. That identity lives in the graph.
pub fn ValuePort(comptime Key: type) type {
    return struct {
        binding: Key,
        property: Property,
        projections: []const Projection = &.{},
        stored_observation: bool = false,
        // A projection through an erased receiver uses the declaration's role.
        receiver_role: ?Graph.GlobalTypeId = null,

        // A structural view borrows the existing layout. A named place
        // and an evaluated expression differ only in their local key.
        const Leaf = @This();
        pub const View = struct {
            layout: []const Leaf,
            key: Key,
            prefix: []const Projection,

            pub fn member(self: View, port: Leaf) ?[]const Projection {
                if (port.binding != self.key) return null;
                return port.relativeTo(self.prefix);
            }

            /// A stored observation is part of the carrier. Following
            /// it reaches borrowed state outside this move or destruction.
            pub fn contained(self: View, port: Leaf) ?[]const Projection {
                const suffix = self.member(port) orelse return null;
                for (suffix) |step| if (step == .dereference) return null;
                return suffix;
            }

            // Project without allocating a second copy of the path.
            // A plain field may have no ports at all.
            pub fn child(self: View, step: Projection) ?View {
                for (self.layout) |port| {
                    const path = self.member(port) orelse continue;
                    if (path.len != 0 and path[0].eql(step))
                        return Leaf.view(self.layout, self.key, port.projections[0 .. self.prefix.len + 1]);
                }
                return null;
            }

            pub fn custody(self: View) !Property {
                // A payload and its choice share one token. Interior
                // fields of that payload keep their complete paths.
                if (self.prefix.len == 1 and self.prefix[0] == .dereference) {
                    const root = Leaf.view(self.layout, self.key, &.{});
                    return (root.get(&.{}, .custody) orelse return error.UnsupportedProjection).property;
                }
                const root = Leaf.view(self.layout, self.key, custodyPath(self.prefix));
                return (root.get(&.{}, .value_custody) orelse return error.UnsupportedProjection).property;
            }

            /// A move carries custody. The version belongs to the field's
            /// place, even when it is private to the current function.
            pub fn property(self: View, suffix: []const Projection, kind: Property.Kind) ?Property {
                return (self.selected(suffix, kind) orelse return null).property;
            }

            fn selected(self: View, suffix: []const Projection, kind: Property.Kind) ?Leaf {
                const key = if (kind == .value_generation) .value_custody else kind.valueKind();
                var leaf = self.get(suffix, key) orelse return null;
                if (kind == .value_generation) leaf.property.kind = kind;
                return leaf;
            }

            pub fn get(self: View, suffix: []const Projection, kind: Property.Kind) ?Leaf {
                for (self.layout) |port| {
                    const path = self.member(port) orelse continue;
                    if (!sameProjectionPath(path, suffix)) continue;
                    if (port.property.kind == kind) return port;
                    // A lexical owner uses its storage ports at the root.
                    if (port.projections.len == 0 and Property.isLexicalRegion(port.property.region) and port.property.kind.valueKind() == kind) return port;
                }
                return null;
            }
        };

        pub fn view(layout: []const Leaf, key: Key, prefix: []const Projection) View {
            return .{ .layout = layout, .key = key, .prefix = prefix };
        }

        pub fn privatePosition(self: @This()) bool {
            return self.projections.len != 0 and Property.isLexicalRegion(self.property.region) and
                (self.property.kind == .generation or self.property.kind == .value_occupied);
        }

        pub fn placeRoot(layout: []const @This(), region: u32) ?@This() {
            const kind: Property.Kind = if (Property.isLexicalRegion(region)) .occupancy else .generation;
            for (layout) |port| {
                if (port.property.region == region and port.property.kind == kind and port.projections.len == 0) return port;
            }
            return null;
        }

        // Express a field relative to the selected place, skipping
        // the pointer slot when a parameter denotes its referent.
        pub fn relativeTo(self: @This(), prefix: []const Projection) ?[]const Projection {
            if (self.projections.len < prefix.len or !sameProjectionPath(self.projections[0..prefix.len], prefix)) return null;
            return self.projections[prefix.len..];
        }

        pub fn memberPath(self: @This(), binding: Key, indirect: bool) ?[]const Projection {
            if (self.binding != binding) return null;
            return if (indirect) self.relativeTo(&.{.dereference}) else self.projections;
        }

        pub fn ownedPath(self: @This(), binding: Key, indirect: bool) ?[]const Projection {
            if (self.property.kind != .value_custody) return null;
            const member = self.memberPath(binding, indirect) orelse return null;
            return if (member.len != 0) member else null;
        }
    };
}

/// A transient query borrows the two layouts already built for a
/// function. Publication retains only the selected property terms.
pub const Member = struct {
    const Port = ValuePort(GlobalBindingId);
    inputs: []const Port,
    values: []const Port,
    path: []const Projection,
    next: ?*const Member = null,
    capture: ?*const Capture = null,

    pub fn create(arena: std.mem.Allocator, inputs: []const Port, values: []const Port, path: []const Projection) !*const Member {
        // A dereference separates two contiguous paths. Only this edge
        // reads a new origin. Empty segments address the whole value.
        const fields = try arena.dupe(Projection, path);
        var next: ?*const Member = null;
        var end = fields.len;
        while (true) {
            var start = end;
            while (start != 0 and fields[start - 1] != .dereference) start -= 1;
            const member = try arena.create(Member);
            member.* = .{ .inputs = inputs, .values = values, .path = fields[start..end], .next = next };
            if (start == 0) return member;
            next = member;
            end = start - 1;
        }
    }

    // Existing paths can have other consumers. Extend the spine,
    // reusing its immutable projections and the complete suffix.
    pub fn followedBy(self: *const Member, arena: std.mem.Allocator, suffix: *const Member) !*const Member {
        return self.link(arena, suffix, null);
    }

    // Locate the erased step from the end. The handle can itself be
    // stored in a field. Steps beyond the receiver keep their typed paths.
    pub fn withCapture(self: *const Member, arena: std.mem.Allocator, capture: Capture) !*const Member {
        const key = try arena.create(Capture);
        key.* = capture;
        return self.link(arena, null, key);
    }

    fn link(self: *const Member, arena: std.mem.Allocator, suffix: ?*const Member, capture: ?*const Capture) !*const Member {
        var at: ?*const Member = null;
        if (capture) |key| {
            var end = self;
            for (key.suffix) |step| {
                // A known prefix can already have selected the captured slot.
                // Only the remaining typed loads need to be bound here.
                if (step == .dereference) end = end.next orelse return self;
            }
            at = self;
            while (end.next) |next| : (end = next) at = at.?.next;
            if (!sameProjectionPath(key.fields, at.?.path)) return error.UnsupportedProjection;
        }
        var head: ?*const Member = null;
        var tail = &head;
        var cursor: ?*const Member = self;
        while (cursor) |input| : (cursor = input.next) {
            const node = try arena.create(Member);
            node.* = input.*;
            if (input == at) node.capture = capture;
            tail.* = node;
            tail = &node.next;
        }
        tail.* = suffix;
        return head.?;
    }

    /// Liveness and selection must agree even before the container is
    /// bound. A capture follows its typed role, an ordinary field its path.
    pub fn matches(self: Member, port: Port, prefix: usize) bool {
        if (self.capture) |key| return key.matches(port, prefix) or (key.terminal != null and key.match(port, prefix, .direct));
        return sameProjectionPath(self.path, port.projections[prefix..]);
    }

    /// Reuse the original slot, including its saved version, when
    /// conformance identified the role with the terminal capability.
    fn direct(self: Member, position: Property) bool {
        const key = self.capture orelse return false;
        if (key.suffix.len == 0 or self.next == null or self.next.?.next != null) return false;
        const port = self.find(position, .reference_origin) orelse return false;
        return key.match(port, port.projections.len - self.path.len, .direct);
    }

    fn field(self: Member, view: Port.View, kind: Property.Kind) ?Port {
        if (self.capture == null) return view.selected(self.path, kind);
        for (view.layout) |port| {
            if (port.property.kind != kind or view.member(port) == null) continue;
            if (self.matches(port, view.prefix.len)) return port;
        }
        return null;
    }

    fn formal(self: Member, view: Port.View, kind: Property.Kind) ?Port {
        if (self.field(view, kind)) |port| return port;
        // An immutable input may name its target directly. The port's
        // identity then supplies the origin, never its reaching version.
        return if (kind == .reference_origin) self.field(view, .generation) else null;
    }

    /// Only a statically capture-free receiver can supply an absent
    /// role. An unknown layout or missing observation is not a proof.
    pub fn plainReceiver(self: Member, graph: *const Graph.GlobalSemanticGraph, location: Property) bool {
        if (self.path.len == 0 or (self.capture == null and self.next != null) or location.kind != .generation) return false;
        if (Property.isLexicalRegion(location.region)) {
            const key = Property.lexicalOrdinal(location.region);
            if (key >= graph.bindings.items.len) return false;
            for (self.values) |port| {
                if (port.property.region == location.region and port.property.kind == .generation and port.projections.len != 0) return false;
            }
            return shape.isPlainValue(graph, graph.binding(@enumFromInt(key)).ty);
        }
        for (self.inputs) |port| {
            if (!std.meta.eql(port.property, location)) continue;
            const ty = declaredType(graph, port) catch return false;
            const target = shape.projectedType(graph, ty, .dereference) orelse return false;
            return shape.isPlainValue(graph, target);
        }
        return false;
    }

    pub fn resolve(self: Member, location: Property, kind: Property.Kind) ?Property {
        return (self.find(location, kind) orelse return null).property;
    }

    fn find(self: Member, location: Property, kind: Property.Kind) ?Port {
        switch (location.kind) {
            .generation => {
                if (Property.isLexicalRegion(location.region)) {
                    // A separately addressable subobject has an explicit
                    // position in the layout. Whole bindings already use
                    // their binding ordinal, with or without a destructor.
                    for (self.values) |port| {
                        if (port.property.region != location.region or port.property.kind != .generation) continue;
                        return self.field(Port.view(self.values, port.binding, port.projections), kind);
                    }
                    const key: GlobalBindingId = @enumFromInt(Property.lexicalOrdinal(location.region));
                    if (self.field(Port.view(self.values, key, &.{}), kind)) |port| return port;
                    return self.formal(Port.view(self.inputs, key, &.{}), kind);
                }
                // A reference can itself be a component of a formal.
                // Its storage identity selects the prefix, not its binding.
                for (self.inputs) |port| {
                    if (!std.meta.eql(port.property, location)) continue;
                    const slot = Port.view(self.inputs, port.binding, port.projections);
                    return self.formal(slot.child(.dereference) orelse return null, kind);
                }
                return null;
            },
            .value_generation => {
                for ([_][]const Port{ self.inputs, self.values }) |layout| {
                    for (layout) |port| {
                        if (port.property.kind != .value_custody or port.property.region != location.region) continue;
                        const contents = Port.view(layout, port.binding, port.projections);
                        return self.field(contents, kind);
                    }
                }
                return null;
            },
            else => return null,
        }
    }
};

/// The caller supplies one evaluated origin. An optional relative path
/// selects a component of that place at the same memory version.
pub const Selection = struct {
    origin: Property,
    /// Only a projected Virtual capture can bind to an omitted frame.
    receiver_capture: ?*const Graph.GlobalSemanticGraph = null,
    /// Read a stored observation before selecting a property of its referent.
    through: ?*const Member = null,
    member: ?*const Member = null,
    /// The callee's own saved version, if this binding can renew it.
    /// A snapshot held in a replaceable field travels with its contents.
    snapshot: ?u32 = null,

    /// A proved direct binding removes one indirection, never a
    /// validation. Both the grant and the result read the same slot.
    pub fn nextLoadAt(self: *Selection, position: Property) ?*const Member {
        if (self.through orelse self.member) |member| {
            if (member.direct(position)) {
                if (self.through == null) return null;
                self.through = null;
                return member;
            }
        }
        return self.nextLoad();
    }

    /// Advance across exactly one load. A known slot can be bound now.
    /// A conditional slot leaves the same suffix for graph substitution.
    pub fn nextLoad(self: *Selection) ?*const Member {
        if (self.through) |load| {
            self.through = load.next;
            return load;
        }
        const field = self.member orelse return null;
        self.member = field.next orelse return null;
        return field;
    }
};
