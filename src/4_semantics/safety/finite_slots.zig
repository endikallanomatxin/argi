//! Mutable transfer scratch over a fixed layout. Published dataflow states
//! must own their snapshots. Rows name storage; columns name producers.
const std = @import("std");
const observation_model = @import("loop_observation.zig");
const Observation = observation_model.Observation;
const Initialization = @import("value_state.zig").Initialization;
const AccessRestriction = @import("facts.zig").AccessRestriction;

/// Possible outstanding obligations. Positive bits cannot authorize a
/// move or destruction. That requires a separate unique selection proof.
pub const Custody = packed struct(u2) {
    current: bool = false,
    historical: bool = false,

    pub fn join(left: Custody, right: Custody) Custody {
        return .{ .current = left.current or right.current, .historical = left.historical or right.historical };
    }

    pub fn covers(self: Custody, other: Custody) bool {
        return (!other.current or self.current) and (!other.historical or self.historical);
    }

    pub fn age(self: Custody) Custody {
        return .{ .historical = self.current or self.historical };
    }
};

/// Suspended authority from a statically named execution site. Historical
/// restrictions can represent several still-pending receipts.
const Restriction = packed struct(u6) {
    current: AccessRestriction = .{},
    historical: AccessRestriction = .{},

    fn include(self: Restriction, incoming: Restriction) Restriction {
        return .{ .current = self.current.join(incoming.current), .historical = self.historical.join(incoming.historical) };
    }

    fn covers(self: Restriction, incoming: Restriction) bool {
        return @as(u6, @bitCast(self.include(incoming))) == @as(u6, @bitCast(self));
    }

    fn age(self: Restriction) Restriction {
        return .{ .historical = self.current.join(self.historical) };
    }
};

/// Construct the immutable overlap relation for authority checks. Unknown
/// referents may alias even when they have distinct symbolic identities.
pub const StorageOverlaps = struct {
    pairs: [][2]usize,
    unknown: []usize,

    pub fn deinit(self: StorageOverlaps, allocator: std.mem.Allocator) void {
        allocator.free(self.unknown);
        allocator.free(self.pairs);
    }
};

pub fn storageOverlaps(
    allocator: std.mem.Allocator,
    graph: *const @import("../global/graph.zig").GlobalSemanticGraph,
    storage: []const @import("facts.zig").StorageIdentity,
) !StorageOverlaps {
    var pairs: std.ArrayList([2]usize) = .empty;
    defer pairs.deinit(allocator);
    var unknown: std.ArrayList(usize) = .empty;
    defer unknown.deinit(allocator);
    const graph_mod = @import("../global/graph.zig");
    var last_by_root: std.AutoHashMapUnmanaged(graph_mod.GlobalBindingId, usize) = .empty;
    defer last_by_root.deinit(allocator);
    const previous = try allocator.alloc(?usize, storage.len);
    defer allocator.free(previous);
    for (storage, 0..) |left, i| {
        if (left == .symbolic or hasIndirectProjection(left.place)) {
            try unknown.append(allocator, i);
            continue;
        }
        const group = try last_by_root.getOrPut(allocator, left.place.root);
        previous[i] = if (group.found_existing) group.value_ptr.* else null;
        group.value_ptr.* = i;
        var candidate = previous[i];
        while (candidate) |j| : (candidate = previous[j]) {
            if (@import("access_bounds.zig").storageMayOverlap(graph, left.place, storage[j].place))
                try pairs.append(allocator, .{ j, i });
        }
    }
    const owned_pairs = try pairs.toOwnedSlice(allocator);
    errdefer allocator.free(owned_pairs);
    return .{ .pairs = owned_pairs, .unknown = try unknown.toOwnedSlice(allocator) };
}

fn hasIndirectProjection(storage: @import("facts.zig").Place) bool {
    for (storage.projections) |projection| {
        if (projection == .dereference) return true;
    }
    return false;
}

pub const Slots = struct {
    /// The concrete domain can change when its producing handle is renewed.
    /// Both rows are assigned once, before the first transfer.
    pub const OpaqueRows = struct {
        producer: usize,
        current: usize,
        historical: usize,
    };

    pub const Layout = struct {
        slots: usize,
        producers: usize,
        receipt_sites: usize = 0,
        choice_tests: usize = 0,
        /// Sorted caller-frame regions for tracked reference targets.
        reference_regions: []const usize = &.{},

        opaque_rows: []const OpaqueRows = &.{},
        /// Symmetric pairs from the typed overlap analysis. Overlap is not
        /// transitive: disjoint siblings may both overlap a whole record.
        overlaps: []const [2]usize = &.{},
        /// Regions that may alias every slot, in ascending slot order.
        unknown_overlaps: []const usize = &.{},

        fn regionIndex(self: Layout, region: usize) ?usize {
            return std.sort.binarySearch(usize, self.reference_regions, region, struct {
                fn compare(wanted: usize, candidate: usize) std.math.Order {
                    return std.math.order(wanted, candidate);
                }
            }.compare);
        }

        fn targetWords(self: Layout) usize {
            if (self.reference_regions.len == 0) return 0;
            // Bit zero represents an untracked target.
            return self.reference_regions.len / @bitSizeOf(usize) + 1;
        }

        /// Each opaque row belongs to exactly one domain. Sharing a row
        /// would let renewal of one domain clear another domain's contents.
        fn validate(self: Layout, allocator: std.mem.Allocator) !void {
            for (self.reference_regions, 0..) |region, index| {
                if (region >= self.slots or (index != 0 and self.reference_regions[index - 1] >= region))
                    return error.InvalidReferenceRegion;
            }
            for (self.unknown_overlaps, 0..) |slot, index| {
                if (slot >= self.slots or (index != 0 and self.unknown_overlaps[index - 1] >= slot))
                    return error.InvalidStorageOverlap;
            }
            for (self.overlaps) |pair| {
                if (pair[0] >= self.slots or pair[1] >= self.slots or pair[0] == pair[1])
                    return error.InvalidStorageOverlap;
            }
            if (self.opaque_rows.len == 0) return;
            var used = try std.DynamicBitSetUnmanaged.initEmpty(allocator, self.slots);
            defer used.deinit(allocator);
            for (self.opaque_rows) |rows| {
                if (rows.producer >= self.producers or rows.current >= self.slots or rows.historical >= self.slots or
                    rows.current == rows.historical or used.isSet(rows.current) or used.isSet(rows.historical))
                    return error.InvalidOpaqueLayout;
                used.set(rows.current);
                used.set(rows.historical);
            }
        }
    };

    pub const Selection = struct {
        destination: usize,
        receiver: usize,
        region: usize,
        mode: Access = .read,
    };

    /// Lower the observation component of a checked selection result. A
    /// backing relation proves extent only. The resolver supplies separate
    /// checked initializedness and authority evidence for the chosen region.
    pub fn lowerSelection(
        effect: @import("facts.zig").ValueEffect,
        destination: usize,
        mode: Access,
        resolver: anytype,
    ) !Transfer {
        const relation = effect.reference_relation orelse return error.UnsupportedFiniteSelection;
        if (!@import("facts.zig").ReferenceRelation.implies(relation.grade, .checked_backing))
            return error.UnsupportedFiniteSelection;
        const resolved = resolver.initializedRegion(relation.source, mode) orelse return error.UnresolvedFiniteSelection;
        return .{ .select = .{ .destination = destination, .receiver = resolved.receiver, .region = resolved.region, .mode = mode } };
    }

    /// Call access requirements run against the entry state. Resolve each
    /// may-target, including aliases. An unresolved footprint cannot be
    /// interpreted as an empty set of accesses.
    pub fn lowerSummaryAccesses(
        allocator: std.mem.Allocator,
        call: @import("summary_view.zig").Call,
        resolver: anytype,
    ) ![]Transfer {
        if (call.summary.unknown_access) return error.UnsupportedFiniteAccess;
        var operations: std.ArrayList(Transfer) = .empty;
        defer operations.deinit(allocator);
        for (0..call.summary.input_accesses.len) |index| {
            const row = call.access(index);
            const bound = switch (row.target) {
                .reference => |reference| reference,
                // The mapping still needs entry-state traversal validation.
                .unresolved, .domain => return error.UnresolvedFiniteAccess,
            };
            const value = bound.value;
            const exact_symbolic = value.referenced_place == null and
                value.mutation_places.len == 0 and value.symbolic_pointees.len == 1 and
                value.opaque_provenance.len == 0;
            const exact_place = value.referenced_place != null and
                value.mutation_places.len == 0 and value.symbolic_pointees.len == 0;
            if (value.reference_target_incomplete or
                !(value.reference_coverage_complete or exact_place or exact_symbolic))
                return error.UnresolvedFiniteAccess;

            if (value.referenced_place) |place|
                try appendAccess(allocator, &operations, resolver, .{ .place = place }, bound.projections, row.effect.mode);
            for (value.mutation_places) |place|
                try appendAccess(allocator, &operations, resolver, .{ .place = place }, bound.projections, row.effect.mode);
            for (value.symbolic_pointees) |identity|
                try appendAccess(allocator, &operations, resolver, .{ .symbolic = identity }, bound.projections, row.effect.mode);
        }
        for (call.summary.global_accesses) |access| {
            try appendAccess(allocator, &operations, resolver, .{ .place = .{ .root = @enumFromInt(access.binding) } }, &.{}, access.mode);
        }
        return operations.toOwnedSlice(allocator);
    }

    fn appendAccess(
        allocator: std.mem.Allocator,
        operations: *std.ArrayList(Transfer),
        resolver: anytype,
        storage: @import("facts.zig").StorageIdentity,
        projections: []const @import("facts.zig").Projection,
        mode: Access,
    ) !void {
        const slot = resolver.storageSlot(storage, projections) orelse return error.UnresolvedFiniteAccess;
        try operations.append(allocator, .{ .require_access = .{ .slot = slot, .mode = mode } });
    }

    pub const ProducerInvalidation = struct { producer: usize, definite: bool };

    pub const ProducerStorage = struct {
        producer: usize,
        storage: @import("facts.zig").StorageIdentity,
    };

    pub const DomainFrame = struct {
        const facts = @import("facts.zig");
        const Call = @import("summary_view.zig").Call;

        state: Slots,
        /// The index is the finite slot. Symbolic regions do not certify
        /// an exact place for an intermediate reference traversal.
        identities: []const ?facts.StorageIdentity,
        /// Entry snapshots indexed by the callee-relative route to the
        /// handle, excluding the selected domain.
        handles: []const Handle,

        pub const Handle = struct { route: facts.InputPath, slot: usize };

        fn handleSlot(self: DomainFrame, captured: Call.CapturedDomain) ?usize {
            var route = captured.route;
            route.storage_domain = null;
            for (self.handles) |handle| if (handle.route.eql(route)) return handle.slot;
            return null;
        }

        fn findSlot(self: DomainFrame, identity: facts.StorageIdentity) ?usize {
            for (self.identities, 0..) |entry, slot| {
                if (entry) |candidate| if (candidate.eql(identity)) return slot;
            }
            return null;
        }

        pub fn observedTarget(self: DomainFrame, place: facts.Place) ?facts.Place {
            const slot = self.findSlot(.{ .place = place }) orelse return null;
            if (!self.state.canAccessReference(slot, .read, false)) return null;
            var targets = self.state.knownTargets(slot) orelse return null;
            const region = targets.next() orelse return null;
            if (targets.next() != null) return null;
            const identity = self.identities[region] orelse return null;
            return if (identity == .place) identity.place else null;
        }

        fn canAccess(self: DomainFrame, identity: facts.StorageIdentity, mode: Access) bool {
            const slot = self.findSlot(identity) orelse return false;
            if (identity == .symbolic and std.mem.indexOfScalar(usize, self.state.layout.unknown_overlaps, slot) == null)
                return false;
            return !self.state.accessSuspended(slot, mode) and
                (mode != .read or self.state.initialization[slot].definitelyInitialized());
        }

        pub fn checksInvalidation(self: DomainFrame, captured: Call.CapturedDomain) bool {
            if (self.identities.len != self.state.layout.slots) return false;
            const handle = self.handleSlot(captured) orelse return false;
            if (handle >= self.identities.len or !self.state.initialization[handle].definitelyInitialized() or
                self.state.accessSuspended(handle, .read) or self.state.unobserved[handle])
                return false;
            for (self.state.observationRow(handle)) |witness| {
                if (witness.current_ended or witness.historical) return false;
            }
            if (!captured.mapping.traversalsMatch(self)) return false;
            for (captured.mapping.required_reads) |identity| {
                if (!self.canAccess(identity, .read)) return false;
            }
            for (captured.mapping.storages) |place| {
                if (!self.canAccess(.{ .place = place }, .write)) return false;
            }
            for (captured.mapping.symbolic_pointees) |identity| {
                if (!self.canAccess(.{ .symbolic = identity }, .write)) return false;
            }
            return true;
        }
    };

    /// Lower the observation component of a selected outcome. The resolver
    /// certifies the mapping and its traversal and authority in the entry
    /// state. The frame supplies one storage identity per tracked producer.
    pub fn lowerInvalidations(
        allocator: std.mem.Allocator,
        graph: *const @import("../global/graph.zig").GlobalSemanticGraph,
        call: @import("summary_view.zig").Call,
        producers: []const ProducerStorage,
        resolver: anytype,
    ) ![]Transfer {
        var operations: std.ArrayList(Transfer) = .empty;
        defer operations.deinit(allocator);
        for (0..call.summary.invalidated_domains.len) |index| {
            const domain = call.invalidation(index) orelse return error.UnresolvedFiniteInvalidation;
            if (!resolver.checksInvalidation(domain)) return error.UnresolvedFiniteInvalidation;
            const targets = domain.mapping.storages;
            const symbolic = domain.mapping.symbolic_pointees;
            if (targets.len == 0 and symbolic.len == 0) return error.UnresolvedFiniteInvalidation;
            for (targets) |target| {
                for (target.projections) |projection| {
                    if (projection == .dereference or projection == .dynamic_index)
                        return error.UnresolvedFiniteInvalidation;
                }
            }
            for (producers) |entry| {
                var definite = true;
                var possible = symbolic.len != 0;
                for (targets) |target| {
                    definite = definite and entry.storage == .place and target.isPrefixOf(entry.storage.place);
                    possible = possible or entry.storage == .symbolic or
                        @import("access_bounds.zig").storageMayOverlap(graph, target, entry.storage.place);
                }
                for (symbolic) |identity| definite = definite and entry.storage.eql(.{ .symbolic = identity });
                if (possible) try operations.append(allocator, .{ .invalidate_observations = .{
                    .producer = entry.producer,
                    .definite = definite,
                } });
            }
        }
        return operations.toOwnedSlice(allocator);
    }

    pub const ReferenceWrite = struct {
        destination: usize,
        source: usize,
        definite: bool,
    };

    /// Lower the copied-reference component of an already selected summary.
    /// Resolve paths against entry storage. The resolver certifies reference
    /// slots and reports whether the destination is a singleton.
    pub fn lowerReferencePostStates(
        allocator: std.mem.Allocator,
        posts: []const @import("facts.zig").PlacePostState,
        resolver: anytype,
    ) ![]ReferenceWrite {
        const writes = try allocator.alloc(ReferenceWrite, posts.len);
        errdefer allocator.free(writes);
        for (posts, writes) |post, *write| {
            if (post.initializedness != .initialized or post.initialization == .preserved or
                post.reference_targets != null or post.reference_refresh or post.ends_previous_roots or post.refreshes_storage_generation or
                post.requires_available_destination or post.opaque_ownership != .none or
                post.opaque_storage != null or post.may_repopulate_opaque_storage)
                return error.UnsupportedFinitePostState;
            const sources = post.value.input_place_values;
            if (sources.len != 1 or !@import("summaries.zig").valueEffectEql(post.value, .{ .input_place_values = sources }))
                return error.UnsupportedFinitePostState;
            const source = resolver.referenceSlot(sources[0]) orelse return error.UnresolvedFinitePostState;
            if (!source.singleton) return error.UnresolvedFinitePostState;
            const target = resolver.referenceSlot(post.target) orelse return error.UnresolvedFinitePostState;
            write.* = .{
                .destination = target.slot,
                .source = source.slot,
                .definite = target.singleton and post.initialization == .definite,
            };
        }
        return writes;
    }

    /// Transfer operands are resolved against the immutable layout before
    /// solving. The lowering must prove each exact destination and encode
    /// only the success edge of a checked selection.
    pub const Relocation = struct {
        domain: OpaqueRows,
        receiver: usize,
        /// Exact storage slots assigned by the same relocation. The
        /// lowering proves their relation to the receiver's backing field.
        updated_fields: []const usize = &.{},
        conditional: bool = false,
    };

    /// A proposition about a fixed selector. Lowering must set or forget
    /// affected propositions when an operation replaces their subject.
    pub const ChoiceFact = struct { test_index: usize, matches: bool };

    pub const Transfer = union(enum) {
        produce: usize,
        initialize_plain: usize,
        /// Apply an already authorized invalidation. A may-alias producer
        /// retains both the live and ended possibilities.
        invalidate_observations: ProducerInvalidation,
        set_choice: ChoiceFact,
        forget_choice: usize,
        /// Explicit cleanup or a move has discharged the slot's custody.
        end_lexical_slot: struct { slot: usize, producer: usize },
        relocate_backing: Relocation,
        // The contents effect of a checked element relocation. Its
        // observation retirements are supplied separately by the lowering.
        // Selected indices need not identify singleton rows.
        retain_relocated_opaque_contents: struct {
            source: OpaqueRows,
            source_receiver: usize,
            destination: OpaqueRows,
            destination_receiver: usize,
        },
        destroy_opaque_contents: OpaqueRows,
        establish_owner: struct { slot: usize, producer: usize },
        // The lowering certifies a whole owning source slot and the checked
        // insertion of its value into the destination region.
        move_owner_to_opaque: struct { source: usize, receiver: usize, domain: OpaqueRows },
        observe: struct { slot: usize, producer: usize, region: ?usize = null },
        copy_reference: ReferenceWrite,
        copy_reference_to_candidates: struct { source: usize, destinations: []const usize },
        reference_post_states: []const ReferenceWrite,
        select: Selection,
        require_reference_access: struct { slot: usize, mode: Access = .read, require_initialized_region: bool = false },
        /// Store into initialized reference slots selected by a tracked address.
        store_reference: struct { address: usize, source: usize },
        require_initialized: usize,
        extract_opaque_element: struct { selection: Selection, domain: OpaqueRows, result_producer: usize },
        require_access: struct { slot: usize, mode: Access, concurrent: bool = false },
        suspend_access: struct { slot: usize, receipt_site: usize, exclusive: bool, concurrent: bool = false },
        start_execution: usize,
        complete_execution: usize,

        fn valid(self: Transfer, layout: Layout) bool {
            return switch (self) {
                .produce => |producer| producer < layout.producers,
                .initialize_plain => |slot| slot < layout.slots,
                .invalidate_observations => |effect| effect.producer < layout.producers,
                .set_choice => |fact| fact.test_index < layout.choice_tests,
                .forget_choice => |test_index| test_index < layout.choice_tests,
                .end_lexical_slot => |end| end.slot < layout.slots and end.producer < layout.producers,
                .relocate_backing => |relocation| validRelocation(layout, relocation),
                .retain_relocated_opaque_contents => |move| hasDomain(layout, move.source) and hasDomain(layout, move.destination) and
                    validSelection(layout, domainAccess(move.source_receiver, move.source)) and
                    validSelection(layout, domainAccess(move.destination_receiver, move.destination)),
                .destroy_opaque_contents => |domain| hasDomain(layout, domain),
                .establish_owner => |new_owner| new_owner.slot < layout.slots and new_owner.producer < layout.producers,
                .move_owner_to_opaque => |move| hasDomain(layout, move.domain) and move.source != move.receiver and
                    validSelection(layout, .{
                        .receiver = move.receiver,
                        .destination = move.source,
                        .region = move.domain.current,
                        .mode = .write,
                    }),
                .observe => |reference| reference.slot < layout.slots and reference.producer < layout.producers and
                    (reference.region == null or layout.regionIndex(reference.region.?) != null),
                .copy_reference => |write| validWrite(layout, write),
                .copy_reference_to_candidates => |write| blk: {
                    if (write.source >= layout.slots or write.destinations.len == 0) break :blk false;
                    for (write.destinations) |destination| if (destination >= layout.slots) break :blk false;
                    break :blk true;
                },
                .reference_post_states => |writes| for (writes) |write| {
                    if (!validWrite(layout, write)) break false;
                } else true,
                .select => |selection| validSelection(layout, selection),
                .require_reference_access => |access| access.slot < layout.slots and layout.reference_regions.len != 0,
                .store_reference => |store| store.address < layout.slots and store.source < layout.slots and layout.reference_regions.len != 0,
                .extract_opaque_element => |op| hasDomain(layout, op.domain) and validSelection(layout, op.selection) and
                    op.selection.mode == .write and op.selection.region == op.domain.current and
                    op.result_producer < layout.producers and op.result_producer != op.domain.producer,
                .require_access => |access| access.slot < layout.slots,
                .require_initialized => |slot| slot < layout.slots,
                .suspend_access => |loan| loan.slot < layout.slots and loan.receipt_site < layout.receipt_sites,
                .start_execution, .complete_execution => |site| site < layout.receipt_sites,
            };
        }

        fn validRelocation(layout: Layout, relocation: Relocation) bool {
            if (!hasDomain(layout, relocation.domain) or
                !validSelection(layout, domainAccess(relocation.receiver, relocation.domain))) return false;
            for (relocation.updated_fields) |field| {
                if (!validSelection(layout, domainAccess(field, relocation.domain))) return false;
            }
            return true;
        }

        fn domainAccess(receiver: usize, domain: OpaqueRows) Selection {
            return .{ .receiver = receiver, .destination = receiver, .region = domain.current, .mode = .write };
        }

        fn validWrite(layout: Layout, write: ReferenceWrite) bool {
            return write.destination < layout.slots and write.source < layout.slots;
        }

        fn validSelection(layout: Layout, selection: Selection) bool {
            if (selection.destination >= layout.slots or selection.receiver >= layout.slots or selection.region >= layout.slots)
                return false;
            for (layout.opaque_rows) |domain| {
                if (selection.region == domain.historical or
                    selection.receiver == domain.current or selection.receiver == domain.historical or
                    selection.destination == domain.current or selection.destination == domain.historical)
                    return false;
            }
            return true;
        }

        fn hasDomain(layout: Layout, domain: OpaqueRows) bool {
            for (layout.opaque_rows) |declared| if (std.meta.eql(declared, domain)) return true;
            return false;
        }

        fn requiredSelection(self: Transfer) ?Selection {
            return switch (self) {
                .select => |selected| selected,
                .extract_opaque_element => |extraction| extraction.selection,
                else => null,
            };
        }

        fn requiresCheck(self: Transfer) bool {
            return self.requiredSelection() != null or self == .relocate_backing or self == .move_owner_to_opaque or self == .establish_owner or self == .retain_relocated_opaque_contents or self == .end_lexical_slot or self == .require_access or self == .require_initialized or self == .require_reference_access or self == .store_reference;
        }

        pub fn apply(self: Transfer, state: Slots, allocator: std.mem.Allocator) !void {
            if (self == .store_reference) {
                if (!self.valid(state.layout)) return error.InvalidFiniteOperand;
                const store = self.store_reference;
                if (state.accessSuspended(store.source, .read)) return error.UnprovedAuthority;
                if (!state.initialization[store.source].definitelyInitialized() or
                    !state.canAccessReference(store.address, .write, true))
                    return error.UnprovedObservation;
            }
            if (self == .require_reference_access) {
                if (!self.valid(state.layout)) return error.InvalidFiniteOperand;
                const access = self.require_reference_access;
                if (!state.canAccessReference(access.slot, access.mode, access.require_initialized_region)) return error.UnprovedObservation;
            }
            if (self == .require_initialized) {
                if (!self.valid(state.layout)) return error.InvalidFiniteOperand;
                if (!state.initialization[self.require_initialized].definitelyInitialized()) return error.UnprovedObservation;
            }
            if (self == .require_access) {
                if (!self.valid(state.layout)) return error.InvalidFiniteOperand;
                const access = self.require_access;
                if (state.isAccessBlocked(access.slot, access.mode, access.concurrent)) return error.UnprovedAuthority;
            }
            if (self == .retain_relocated_opaque_contents) {
                if (!self.valid(state.layout)) return error.InvalidFiniteOperand;
                const move = self.retain_relocated_opaque_contents;
                if (!state.canSelect(domainAccess(move.source_receiver, move.source)) or
                    !state.canSelect(domainAccess(move.destination_receiver, move.destination)))
                    return error.UnprovedObservation;
            }
            if (self == .relocate_backing) {
                if (!self.valid(state.layout)) return error.InvalidFiniteOperand;
                const relocation = self.relocate_backing;
                if (!state.canUpdateBacking(relocation.receiver, relocation.domain)) return error.UnprovedObservation;
                for (relocation.updated_fields) |field| {
                    if (!state.canUpdateBacking(field, relocation.domain)) return error.UnprovedObservation;
                }
                const hidden = state.observation(relocation.domain.current, relocation.domain.producer);
                if (hidden.current_live) return error.UnprovedObservation;
            }
            if (self == .end_lexical_slot) {
                if (!self.valid(state.layout)) return error.InvalidFiniteOperand;
                const slot = self.end_lexical_slot.slot;
                if (state.accessSuspended(slot, .write) or state.hasCustody(slot))
                    return error.UnprovedObservation;
            }
            if (self == .establish_owner) {
                if (!self.valid(state.layout)) return error.InvalidFiniteOperand;
                const slot = self.establish_owner.slot;
                if (state.initialization[slot].initialized or state.accessSuspended(slot, .write))
                    return error.UnprovedObservation;
                if (state.hasCustody(slot)) return error.UnprovedObservation;
            }
            if (self == .move_owner_to_opaque) {
                if (!self.valid(state.layout)) return error.InvalidFiniteOperand;
                const move = self.move_owner_to_opaque;
                if (!state.canSelect(.{
                    .receiver = move.receiver,
                    .destination = move.source,
                    .region = move.domain.current,
                    .mode = .write,
                }) or !state.initialization[move.source].definitelyInitialized() or
                    state.accessSuspended(move.source, .write)) return error.UnprovedObservation;
                for (state.observationRow(move.source)) |dependency| {
                    if (dependency.current_ended or dependency.historical) return error.UnprovedObservation;
                }
            }
            if (self.requiredSelection()) |selected| {
                if (!state.canSelect(selected)) return error.UnprovedObservation;
            }
            try self.propagate(state, allocator);
        }

        // Compute the effect of a successful operation. The solver checks
        // its safety precondition against the fixed point before accepting.
        fn propagate(self: Transfer, state: Slots, allocator: std.mem.Allocator) !void {
            switch (self) {
                .produce => |producer| state.age(producer),
                .initialize_plain => |slot| state.clearValue(slot, .{ .initialized = true }),
                .invalidate_observations => |effect| state.retireObservations(effect.producer, effect.definite),
                .set_choice => |fact| state.choices[fact.test_index] = choiceMask(fact.matches),
                .forget_choice => |test_index| state.choices[test_index] = 3,
                .end_lexical_slot => |end| {
                    state.retireObservations(end.producer, true);
                    state.clearValue(end.slot, .{ .deinitialized = true });
                },
                .relocate_backing => |relocation| {
                    if (relocation.conditional) {
                        const relocated = try state.clone(allocator);
                        defer relocated.deinit(allocator);
                        relocated.relocateOpaqueBacking(relocation);
                        state.include(relocated);
                    } else {
                        state.relocateOpaqueBacking(relocation);
                    }
                },
                .retain_relocated_opaque_contents => |move| state.includeOpaqueContents(move.destination.current, move.source.current),
                .destroy_opaque_contents => |domain| state.destroyOpaqueContents(domain),
                .establish_owner => |new_owner| {
                    state.age(new_owner.producer);
                    state.clearValue(new_owner.slot, .{ .initialized = true });
                    state.owner(new_owner.slot, new_owner.producer).current = true;
                },
                .move_owner_to_opaque => |move| {
                    state.transferContents(move.source, move.domain.current);
                    state.clearValue(move.source, .{ .moved = true });
                },
                .observe => |reference| if (reference.region) |region|
                    try state.observeReference(reference.slot, reference.producer, region)
                else
                    state.observeCurrent(reference.slot, reference.producer),
                .copy_reference => |write| state.writeReference(write.destination, write.source, write.definite),
                .copy_reference_to_candidates => |write| {
                    // A weak self-write is idempotent, so evaluating the
                    // source row once also works when it is a candidate.
                    const value = state.referenceValue(write.source);
                    for (write.destinations) |destination| state.writeReferenceValue(destination, value, false);
                },
                .reference_post_states => |writes| try state.applyReferencePostStates(allocator, writes),
                .require_access, .require_reference_access, .require_initialized => {},
                .store_reference => |store| try state.storeReference(allocator, store.address, store.source),
                .suspend_access => |loan| state.suspendLoan(loan.slot, loan.receipt_site, if (loan.exclusive) .write else .read, loan.concurrent),
                .start_execution => |site| state.ageExecution(site),
                .complete_execution => |site| state.completeCurrent(site),
                .extract_opaque_element => |extraction| state.extractOpaqueElement(extraction.selection, extraction.domain, extraction.result_producer),
                .select => |selected| state.writeSelectedReference(selected),
            }
        }
    };

    layout: Layout,
    initialization: []Initialization,
    observations: []Observation,
    targets: []usize,
    unobserved: []bool,
    custody: []Custody,
    restrictions: []Restriction,
    choices: []u2,

    pub fn init(allocator: std.mem.Allocator, layout: Layout) !Slots {
        const count = try std.math.mul(usize, layout.slots, layout.producers);
        const restriction_count = try std.math.mul(usize, layout.slots, layout.receipt_sites);
        try layout.validate(allocator);
        const initialization = try allocator.alloc(Initialization, layout.slots);
        errdefer allocator.free(initialization);
        const observations = try allocator.alloc(Observation, count);
        errdefer allocator.free(observations);
        const custody = try allocator.alloc(Custody, count);
        errdefer allocator.free(custody);
        const restrictions = try allocator.alloc(Restriction, restriction_count);
        errdefer allocator.free(restrictions);
        const choices = try allocator.alloc(u2, layout.choice_tests);
        errdefer allocator.free(choices);
        @memset(choices, 0);
        const targets = try allocator.alloc(usize, try std.math.mul(usize, layout.slots, layout.targetWords()));
        errdefer allocator.free(targets);
        @memset(targets, 0);
        const unobserved = try allocator.alloc(bool, layout.slots);
        @memset(unobserved, false);
        @memset(restrictions, .{});
        @memset(custody, .{});
        @memset(initialization, .{});
        @memset(observations, .{});
        return .{ .layout = layout, .initialization = initialization, .observations = observations, .targets = targets, .custody = custody, .restrictions = restrictions, .unobserved = unobserved, .choices = choices };
    }

    /// Entry slots exist even when the first trip around a loop never
    /// initializes them. Empty lattice state is reserved for accumulation.
    pub fn initEntry(allocator: std.mem.Allocator, layout: Layout) !Slots {
        const state = try init(allocator, layout);
        @memset(state.initialization, .{ .deinitialized = true });
        @memset(state.choices, 3);
        return state;
    }

    /// Copies a state in the same already validated layout.
    pub fn clone(self: Slots, allocator: std.mem.Allocator) !Slots {
        const initialization = try allocator.dupe(Initialization, self.initialization);
        errdefer allocator.free(initialization);
        const observations = try allocator.dupe(Observation, self.observations);
        errdefer allocator.free(observations);
        const custody = try allocator.dupe(Custody, self.custody);
        errdefer allocator.free(custody);
        const restrictions = try allocator.dupe(Restriction, self.restrictions);
        errdefer allocator.free(restrictions);
        const choices = try allocator.dupe(u2, self.choices);
        errdefer allocator.free(choices);
        const targets = try allocator.dupe(usize, self.targets);
        errdefer allocator.free(targets);
        const unobserved = try allocator.dupe(bool, self.unobserved);
        return .{ .layout = self.layout, .initialization = initialization, .observations = observations, .targets = targets, .custody = custody, .restrictions = restrictions, .unobserved = unobserved, .choices = choices };
    }

    pub fn deinit(self: Slots, allocator: std.mem.Allocator) void {
        allocator.free(self.choices);
        allocator.free(self.unobserved);
        allocator.free(self.restrictions);
        allocator.free(self.custody);
        allocator.free(self.targets);
        allocator.free(self.observations);
        allocator.free(self.initialization);
    }

    fn choiceMask(matches: bool) u2 {
        return if (matches) 1 else 2;
    }

    pub fn choicePossibilities(self: Slots, test_index: usize) u2 {
        return self.choices[test_index];
    }

    fn refineChoices(self: Slots, guards: []const ChoiceFact) bool {
        for (guards) |guard| {
            const possible = &self.choices[guard.test_index];
            possible.* &= choiceMask(guard.matches);
            if (possible.* == 0) return false;
        }
        return true;
    }

    pub fn observation(self: Slots, slot: usize, producer: usize) Observation {
        return self.observationRow(slot)[producer];
    }

    fn observationRow(self: Slots, slot: usize) []Observation {
        std.debug.assert(slot < self.layout.slots);
        return self.observations[slot * self.layout.producers ..][0..self.layout.producers];
    }

    fn targetRow(self: Slots, slot: usize) []usize {
        const width = self.layout.targetWords();
        return self.targets[slot * width ..][0..width];
    }

    fn forgetTarget(self: Slots, slot: usize) void {
        const row = self.targetRow(slot);
        @memset(row, 0);
        if (row.len != 0) row[0] = 1;
    }

    /// Publish an observation and its independently certified referent.
    pub fn observeReference(self: Slots, slot: usize, producer: usize, region: usize) !void {
        const index = self.layout.regionIndex(region) orelse return error.InvalidReferenceRegion;
        self.observeCurrent(slot, producer);
        const bits = self.targetRow(slot);
        bits[0] = 0;
        const bit = index + 1;
        bits[bit / @bitSizeOf(usize)] |= @as(usize, 1) << @intCast(bit % @bitSizeOf(usize));
    }

    const TargetIterator = struct {
        regions: []const usize,
        words: []const usize,
        word: usize = 0,
        remaining: usize = 0,

        fn next(self: *TargetIterator) ?usize {
            while (self.remaining == 0) {
                if (self.word == self.words.len) return null;
                self.remaining = self.words[self.word];
                self.word += 1;
            }
            const bit = (self.word - 1) * @bitSizeOf(usize) + @ctz(self.remaining);
            self.remaining &= self.remaining - 1;
            return self.regions[bit - 1];
        }
    };

    fn knownTargets(self: Slots, slot: usize) ?TargetIterator {
        const words = self.targetRow(slot);
        if (words.len == 0 or words[0] & 1 != 0) return null;
        return .{ .regions = self.layout.reference_regions, .words = words };
    }

    fn canAccessReference(self: Slots, slot: usize, mode: Access, require_initialized_region: bool) bool {
        var targets = self.knownTargets(slot) orelse return false;
        var witnessed = false;
        while (targets.next()) |region| {
            if (!self.canSelect(.{ .receiver = slot, .region = region, .destination = slot, .mode = mode }))
                return false;
            // Writing through a current reference to an initialized slot
            // does not require a storage-generation renewal.
            if ((mode == .write or require_initialized_region) and !self.initialization[region].definitelyInitialized()) return false;
            witnessed = true;
        }
        return witnessed;
    }

    fn storeReference(self: Slots, allocator: std.mem.Allocator, address: usize, source: usize) !void {
        var targets = self.knownTargets(address) orelse {
            // Propagation must cover every effect of a known subset.
            // Validation still rejects the unproved address.
            for (self.layout.reference_regions) |region| self.writeReference(region, source, false);
            return;
        };
        const first = targets.next() orelse return;
        const second = targets.next() orelse {
            self.writeReference(first, source, true);
            return;
        };
        // A destination can alias the evaluated address or the source.
        // A weak self-write preserves the source, but the address bitmap
        // needs a snapshot if it can be updated by the store itself.
        const words = try allocator.dupe(usize, targets.words);
        defer allocator.free(words);
        targets.words = words;
        self.writeReference(first, source, false);
        self.writeReference(second, source, false);
        while (targets.next()) |region| self.writeReference(region, source, false);
    }

    pub fn observeCurrent(self: Slots, destination: usize, producer: usize) void {
        self.forgetTarget(destination);
        const row = self.observationRow(destination);
        @memset(row, .{});
        row[producer] = .{ .current_live = true };
        self.initialization[destination] = .{ .initialized = true };
        self.unobserved[destination] = false;
    }

    /// An initialized pointer without a tracked observation cannot
    /// inherit evidence from a different incoming path.
    pub fn writeUnobservedReference(self: Slots, destination: usize) void {
        self.forgetTarget(destination);
        @memset(self.observationRow(destination), .{});
        self.initialization[destination] = .{ .initialized = true };
        self.unobserved[destination] = true;
    }

    /// Write a copied reference into a preassigned storage row. A caller
    /// with multiple possible destinations applies a weak write to each.
    /// This does not copy or discharge owning obligations.
    pub fn writeReference(self: Slots, destination: usize, source: usize, definite: bool) void {
        if (destination == source) return;
        self.writeReferenceValue(destination, self.referenceValue(source), definite);
    }

    const ReferenceValue = struct {
        observations: []const Observation,
        targets: []const usize,
        initialization: Initialization,
        unobserved: bool,
    };

    fn referenceValue(self: Slots, source: usize) ReferenceValue {
        return .{
            .observations = self.observationRow(source),
            .targets = self.targetRow(source),
            .initialization = self.initialization[source],
            .unobserved = self.unobserved[source],
        };
    }

    /// Call post-values use the same entry snapshot. Their destinations
    /// have already been resolved, including possible aliases of writes.
    fn applyReferencePostStates(self: Slots, allocator: std.mem.Allocator, writes: []const ReferenceWrite) !void {
        if (writes.len == 0) return;
        if (writes.len == 1) {
            const write = writes[0];
            self.writeReference(write.destination, write.source, write.definite);
            return;
        }
        const width = self.layout.producers;
        const captures = try allocator.alloc(ReferenceValue, writes.len);
        defer allocator.free(captures);
        const observations = try allocator.alloc(Observation, try std.math.mul(usize, writes.len, width));
        defer allocator.free(observations);
        const target_width = self.layout.targetWords();
        const targets = try allocator.alloc(usize, try std.math.mul(usize, writes.len, target_width));
        defer allocator.free(targets);
        for (writes, captures, 0..) |write, *capture, index| {
            capture.* = self.referenceValue(write.source);
            const row = observations[index * width ..][0..width];
            @memcpy(row, capture.observations);
            capture.observations = row;
            const target_row = targets[index * target_width ..][0..target_width];
            @memcpy(target_row, capture.targets);
            capture.targets = target_row;
        }
        // A definite write kills entry contents, but gives no order
        // between aliased post-values. Keep every possible final value.
        var initialized_targets = try std.DynamicBitSetUnmanaged.initEmpty(allocator, self.layout.slots);
        defer initialized_targets.deinit(allocator);
        for (writes, captures) |write, value| {
            if (!write.definite or initialized_targets.isSet(write.destination)) continue;
            self.writeReferenceValue(write.destination, value, true);
            initialized_targets.set(write.destination);
        }
        for (writes, captures) |write, value|
            self.writeReferenceValue(write.destination, value, false);
    }

    fn writeReferenceValue(self: Slots, destination: usize, value: ReferenceValue, definite: bool) void {
        const stored = self.observationRow(destination);
        if (definite) {
            @memcpy(stored, value.observations);
            @memcpy(self.targetRow(destination), value.targets);
            self.initialization[destination] = value.initialization;
            self.unobserved[destination] = value.unobserved;
        } else {
            for (stored, value.observations) |*old, new| old.* = old.join(new);
            for (self.targetRow(destination), value.targets) |*old, new| old.* |= new;
            self.initialization[destination] = self.initialization[destination].weakWrite(value.initialization);
            self.unobserved[destination] = self.unobserved[destination] or value.unobserved;
        }
    }

    /// On the success edge of a checked selection, the element inherits
    /// the observation dependencies of the receiver. The lowered operation
    /// supplies a region with checked bounds and initialized contents.
    /// A successful selection supplies no custody of the selected value.
    pub fn borrowSelected(self: Slots, selection: Selection) bool {
        if (!self.canSelect(selection)) return false;
        self.writeSelectedReference(selection);
        return true;
    }

    fn writeSelectedReference(self: Slots, selection: Selection) void {
        for (self.layout.opaque_rows) |domain| {
            if (selection.region != domain.current) continue;
            const output = self.observationRow(selection.destination);
            const receiver = self.observationRow(selection.receiver);
            const hidden = self.observationRow(domain.current);
            for (output, receiver, hidden) |*result, witness, dependency|
                result.* = witness.join(dependency);
            self.initialization[selection.destination] = self.initialization[selection.receiver];
            self.unobserved[selection.destination] = self.unobserved[selection.receiver];
            self.forgetTarget(selection.destination);
            return;
        }
        self.writeReference(selection.destination, selection.receiver, true);
        self.forgetTarget(selection.destination);
    }

    fn canSelect(self: Slots, selection: Selection) bool {
        if (!Transfer.validSelection(self.layout, selection)) return false;
        if (self.accessSuspended(selection.receiver, .read) or self.accessSuspended(selection.region, selection.mode)) return false;
        if (self.unobserved[selection.receiver] or !self.initialization[selection.receiver].definitelyInitialized()) return false;
        const source = self.observationRow(selection.receiver);
        var witnessed = false;
        for (source) |dependency| {
            if (dependency.current_ended or dependency.historical) return false;
            witnessed = witnessed or dependency.provesCurrent();
        }
        for (self.layout.opaque_rows) |domain| {
            if (selection.region != domain.current) continue;
            if (!source[domain.producer].provesCurrent()) return false;
            for (self.observationRow(domain.current)) |dependency| {
                if (dependency.current_ended or dependency.historical) return false;
            }
            break;
        }
        return witnessed;
    }

    /// A verified extraction removes one occupied element and transfers
    /// its custody. Aggregate may-facts cannot identify the removed owner.
    fn extractOpaqueElement(self: Slots, selection: Selection, domain: OpaqueRows, result_producer: usize) void {
        std.debug.assert(selection.region == domain.current and selection.mode == .write);
        std.debug.assert(selection.destination != domain.current and selection.destination != domain.historical);
        std.debug.assert(result_producer != domain.producer);
        self.age(result_producer);
        self.retireObservations(domain.producer, true);
        for (0..self.layout.producers) |producer| {
            if (self.owner(domain.current, producer).current) self.retireObservations(producer, false);
        }
        self.observeCurrent(selection.destination, result_producer);
        const result = self.observationRow(selection.destination);
        for (result, self.observationRow(domain.current)) |*retained, dependency|
            retained.* = retained.join(dependency);
        self.owner(selection.destination, result_producer).current = true;
    }

    pub fn owner(self: Slots, slot: usize, producer: usize) *Custody {
        std.debug.assert(slot < self.layout.slots and producer < self.layout.producers);
        return &self.custody[slot * self.layout.producers + producer];
    }

    pub const Access = @import("facts.zig").AccessMode;

    /// The caller has checked compatibility and supplies every overlapping
    /// slot. Shared loans suspend writes; exclusive loans suspend both.
    pub fn suspendAccess(self: Slots, slot: usize, receipt_site: usize, exclusive: bool) void {
        self.suspendLoan(slot, receipt_site, if (exclusive) .write else .read, false);
    }

    fn suspendLoan(self: Slots, slot: usize, receipt_site: usize, mode: Access, concurrent: bool) void {
        const loan = self.restriction(slot, receipt_site);
        loan.current = loan.current.join(.fromLoan(mode, concurrent));
    }

    fn restriction(self: Slots, slot: usize, receipt_site: usize) *Restriction {
        std.debug.assert(slot < self.layout.slots and receipt_site < self.layout.receipt_sites);
        return &self.restrictions[slot * self.layout.receipt_sites + receipt_site];
    }

    pub fn accessSuspended(self: Slots, slot: usize, mode: Access) bool {
        return self.isAccessBlocked(slot, mode, false);
    }

    fn isAccessBlocked(self: Slots, slot: usize, mode: Access, concurrent: bool) bool {
        if (self.layout.receipt_sites == 0) return false;
        for (self.layout.unknown_overlaps) |unknown| {
            if (unknown == slot) {
                for (0..self.layout.slots) |candidate| if (self.hasRestriction(candidate, mode, concurrent)) return true;
                return false;
            }
            if (self.hasRestriction(unknown, mode, concurrent)) return true;
        }
        if (self.hasRestriction(slot, mode, concurrent)) return true;
        for (self.layout.overlaps) |pair| {
            if (pair[0] == slot and self.hasRestriction(pair[1], mode, concurrent)) return true;
            if (pair[1] == slot and self.hasRestriction(pair[0], mode, concurrent)) return true;
        }
        return false;
    }

    fn hasRestriction(self: Slots, slot: usize, mode: Access, concurrent: bool) bool {
        for (0..self.layout.receipt_sites) |site| {
            const loan = self.restriction(slot, site).*;
            if (loan.current.join(loan.historical).blocks(mode, concurrent)) return true;
        }
        return false;
    }

    fn ageExecution(self: Slots, receipt_site: usize) void {
        std.debug.assert(receipt_site < self.layout.receipt_sites);
        for (0..self.layout.slots) |slot| {
            const loan = self.restriction(slot, receipt_site);
            loan.* = loan.age();
        }
    }

    /// Completion is authorized by the exact current receipt, independent
    /// of validity or initialization. Historical loans stay suspended.
    pub fn completeCurrent(self: Slots, receipt_site: usize) void {
        for (0..self.layout.slots) |slot| {
            const loan = self.restriction(slot, receipt_site);
            loan.current = .{};
        }
    }

    /// The caller must already have identified the exact current owner.
    /// Destroying it cannot discharge older instances from the same producer.
    pub fn dischargeCurrent(self: Slots, slot: usize, producer: usize) void {
        self.owner(slot, producer).current = false;
        self.retireObservations(producer, true);
    }

    fn retireObservations(self: Slots, producer: usize, definite: bool) void {
        for (0..self.layout.slots) |index| {
            const row = self.observationRow(index);
            const operation: observation_model.Operation = if (definite) .retire else .may_retire;
            row[producer] = operation.evaluate(row[producer]).observation;
        }
    }

    pub fn retainOpaqueObservation(self: Slots, domain: OpaqueRows, historical: bool, producer: usize, dependency: Observation) void {
        const row = self.observationRow(if (historical) domain.historical else domain.current);
        row[producer] = row[producer].join(dependency);
    }

    /// Clear dependency evidence for a certified exact emptying.
    /// The caller must account for the custody discharged by the operation.
    pub fn emptyCurrentOpaque(self: Slots, domain: OpaqueRows) void {
        @memset(self.observationRow(domain.current), .{});
    }

    /// A verified whole-domain traversal can destroy every instance in
    /// the current backing, including older elements. Its effects on
    /// observations of possible element owners are weak.
    fn destroyOpaqueContents(self: Slots, domain: OpaqueRows) void {
        for (0..self.layout.producers) |producer| {
            const custody = self.owner(domain.current, producer);
            if (custody.current or producer == domain.producer)
                self.retireObservations(producer, producer == domain.producer);
            custody.* = .{};
        }
        self.emptyCurrentOpaque(domain);
    }

    fn hasCustody(self: Slots, slot: usize) bool {
        for (0..self.layout.producers) |producer| {
            const custody = self.owner(slot, producer).*;
            if (custody.current or custody.historical) return true;
        }
        return false;
    }

    fn clearValue(self: Slots, slot: usize, initialization: Initialization) void {
        if (initialization.initialized) self.forgetTarget(slot) else @memset(self.targetRow(slot), 0);
        @memset(self.observationRow(slot), .{});
        for (0..self.layout.producers) |producer| self.owner(slot, producer).* = .{};
        self.initialization[slot] = initialization;
        self.unobserved[slot] = false;
    }

    fn includeOpaqueContents(self: Slots, destination: usize, source: usize) void {
        for (self.observationRow(destination), self.observationRow(source), 0..) |*retained, incoming, producer| {
            retained.* = retained.join(incoming);
            const custody = self.owner(destination, producer);
            custody.* = custody.join(self.owner(source, producer).*);
        }
    }

    fn transferContents(self: Slots, from: usize, to: usize) void {
        const source = self.observationRow(from);
        const destination = self.observationRow(to);
        for (destination, source, 0..) |*retained, *moved, dependency_producer| {
            retained.* = retained.join(moved.*);
            moved.* = .{};
            const old_custody = self.owner(from, dependency_producer);
            const new_custody = self.owner(to, dependency_producer);
            new_custody.* = new_custody.join(old_custody.*);
            old_custody.* = .{};
        }
    }

    /// Apply a production event to every stored observation of this producer.
    /// Age observations and outstanding custody together.
    pub fn age(self: Slots, producer: usize) void {
        self.renewProducer(producer, null);
    }

    /// A verified full relocation moves initialized contents to the new
    /// current backing. Observations of the old backing still age. The
    /// caller proves a unique current source and preservation of contents.
    pub fn renewRelocatingOpaque(self: Slots, domain: OpaqueRows) void {
        self.renewProducer(domain.producer, domain.current);
    }

    fn canUpdateBacking(self: Slots, slot: usize, domain: OpaqueRows) bool {
        return self.canSelect(Transfer.domainAccess(slot, domain)) and !self.accessSuspended(slot, .write);
    }

    fn relocateOpaqueBacking(self: Slots, relocation: Relocation) void {
        const producer = relocation.domain.producer;
        self.renewRelocatingOpaque(relocation.domain);
        // Only checked post-value destinations observe the newly stored
        // backing. Other aliases retain their aged observations.
        self.publishNewObservation(relocation.receiver, producer);
        for (relocation.updated_fields) |field| self.publishNewObservation(field, producer);
    }

    fn publishNewObservation(self: Slots, slot: usize, producer: usize) void {
        const observation_row = self.observationRow(slot);
        observation_row[producer] = observation_model.Operation.observe_new.evaluate(observation_row[producer]).observation;
    }

    fn renewProducer(self: Slots, producer: usize, relocated_row: ?usize) void {
        std.debug.assert(producer < self.layout.producers);
        for (0..self.layout.slots) |slot| {
            const row = self.observationRow(slot);
            row[producer] = row[producer].age();
            const custody = self.owner(slot, producer);
            custody.* = custody.age();
        }
        for (self.layout.opaque_rows) |domain| {
            if (domain.producer != producer or domain.current == relocated_row) continue;
            self.transferContents(domain.current, domain.historical);
        }
    }

    fn sameLayout(self: Slots, incoming: Slots) bool {
        return self.layout.slots == incoming.layout.slots and
            self.layout.producers == incoming.layout.producers and
            self.layout.receipt_sites == incoming.layout.receipt_sites and
            self.layout.choice_tests == incoming.layout.choice_tests and
            self.layout.reference_regions.ptr == incoming.layout.reference_regions.ptr and
            self.layout.reference_regions.len == incoming.layout.reference_regions.len and
            self.layout.unknown_overlaps.ptr == incoming.layout.unknown_overlaps.ptr and
            self.layout.unknown_overlaps.len == incoming.layout.unknown_overlaps.len and
            self.layout.overlaps.ptr == incoming.layout.overlaps.ptr and
            self.layout.overlaps.len == incoming.layout.overlaps.len and
            self.layout.opaque_rows.ptr == incoming.layout.opaque_rows.ptr and
            self.layout.opaque_rows.len == incoming.layout.opaque_rows.len;
    }

    pub fn covers(self: Slots, incoming: Slots) bool {
        std.debug.assert(self.sameLayout(incoming));
        for (self.initialization, incoming.initialization) |a, b| if (!a.covers(b)) return false;
        for (self.observations, incoming.observations) |a, b| if (!a.covers(b)) return false;
        for (self.unobserved, incoming.unobserved) |a, b| if (!a and b) return false;
        for (self.targets, incoming.targets) |a, b| if (a & b != b) return false;
        for (self.custody, incoming.custody) |a, b| if (!a.covers(b)) return false;
        for (self.restrictions, incoming.restrictions) |a, b| if (!a.covers(b)) return false;
        for (self.choices, incoming.choices) |a, b| if (a & b != b) return false;
        return true;
    }

    pub fn include(self: Slots, incoming: Slots) void {
        std.debug.assert(self.sameLayout(incoming));
        for (self.initialization, incoming.initialization) |*a, b| a.* = a.join(b);
        for (self.observations, incoming.observations) |*a, b| a.* = a.join(b);
        for (self.unobserved, incoming.unobserved) |*a, b| a.* = a.* or b;
        for (self.targets, incoming.targets) |*a, b| a.* |= b;
        for (self.custody, incoming.custody) |*a, b| a.* = a.join(b);
        for (self.restrictions, incoming.restrictions) |*a, b| a.* = a.include(b);
        for (self.choices, incoming.choices) |*a, b| a.* |= b;
    }
};

test "safety finite slots age every alias without growing the layout" {
    const a = std.testing.allocator;
    const header = try Slots.init(a, .{ .slots = 3, .producers = 2 });
    defer header.deinit(a);
    const successor = try Slots.init(a, header.layout);
    defer successor.deinit(a);
    successor.observeCurrent(0, 0);
    successor.observeCurrent(1, 0);
    successor.observeCurrent(2, 1);
    successor.age(0);
    successor.observeCurrent(0, 0);
    header.include(successor);

    for (0..100) |_| {
        successor.age(0);
        successor.observeCurrent(0, 0);
        try std.testing.expect(header.covers(successor));
        try std.testing.expect(successor.observation(0, 0).provesCurrent());
        try std.testing.expect(!successor.observation(1, 0).provesCurrent());
        try std.testing.expect(successor.observation(1, 0).historical);
        try std.testing.expect(successor.observation(2, 1).provesCurrent());
    }
    try std.testing.expectEqual(@as(usize, 6), successor.observations.len);
    try std.testing.expectEqual(@as(usize, 0), successor.restrictions.len);
}

test "safety finite slots preserve historical custody after exact current destruction" {
    const a = std.testing.allocator;
    const state = try Slots.init(a, .{ .slots = 2, .producers = 1 });
    defer state.deinit(a);
    const header = try Slots.init(a, state.layout);
    defer header.deinit(a);
    state.owner(0, 0).current = true;
    state.observeCurrent(1, 0);
    state.age(0);
    state.owner(0, 0).current = true;
    state.observeCurrent(1, 0);
    header.include(state);
    state.dischargeCurrent(0, 0);
    try std.testing.expectEqual(Custody{ .historical = true }, state.owner(0, 0).*);
    try std.testing.expect(!state.observation(1, 0).provesCurrent());
    try std.testing.expect(!header.covers(state));
    header.include(state);
    try std.testing.expect(header.covers(state));
    try std.testing.expectEqual(Custody{ .current = true, .historical = true }, header.owner(0, 0).*);
}

test "safety finite opaque rows age with their handle and preserve older hidden dependencies" {
    const a = std.testing.allocator;
    const domain: Slots.OpaqueRows = .{ .producer = 0, .current = 0, .historical = 1 };
    const state = try Slots.init(a, .{ .slots = 2, .producers = 2, .opaque_rows = &.{domain} });
    defer state.deinit(a);
    const header = try Slots.init(a, state.layout);
    defer header.deinit(a);
    state.retainOpaqueObservation(domain, false, 0, .{ .current_live = true });
    state.retainOpaqueObservation(domain, false, 1, .{ .current_live = true });
    state.owner(domain.current, 1).current = true;
    state.age(0);
    state.retainOpaqueObservation(domain, false, 1, .{ .current_live = true });
    state.emptyCurrentOpaque(domain);
    try std.testing.expectEqual(Observation{}, state.observation(domain.current, 1));
    try std.testing.expectEqual(Observation{ .historical = true }, state.observation(domain.historical, 0));
    try std.testing.expect(state.observation(domain.historical, 1).provesCurrent());
    try std.testing.expect(state.owner(domain.historical, 1).current);
    try std.testing.expect(!state.owner(domain.current, 1).current);
    try std.testing.expect(!header.covers(state));
    header.include(state);
    state.age(0);
    try std.testing.expect(header.covers(state));
}

test "safety checked selection borrows old owned elements from a current container" {
    const a = std.testing.allocator;
    const domain: Slots.OpaqueRows = .{ .producer = 0, .current = 3, .historical = 4 };
    const state = try Slots.init(a, .{ .slots = 5, .producers = 2, .opaque_rows = &.{domain} });
    defer state.deinit(a);
    for (0..100) |_| {
        state.age(1);
        state.owner(domain.current, 1).current = true;
    }
    try std.testing.expectEqual(Custody{ .current = true, .historical = true }, state.owner(domain.current, 1).*);
    try std.testing.expect(!state.borrowSelected(.{ .destination = 1, .receiver = 0, .region = domain.current }));
    state.observeCurrent(0, 1);
    try std.testing.expect(!state.borrowSelected(.{ .destination = 1, .receiver = 0, .region = domain.current }));
    state.observeCurrent(0, 0);
    try std.testing.expect(!state.borrowSelected(.{ .destination = 1, .receiver = 0, .region = domain.historical }));
    try std.testing.expect(!state.borrowSelected(.{ .destination = domain.current, .receiver = 0, .region = domain.current }));
    try std.testing.expect(state.borrowSelected(.{ .destination = 1, .receiver = 0, .region = domain.current }));
    try std.testing.expect(state.observation(1, 0).provesCurrent());
    try std.testing.expectEqual(Observation{}, state.observation(1, 1));
    try std.testing.expectEqual(Custody{}, state.owner(1, 1).*);

    state.retainOpaqueObservation(domain, false, 1, .{ .current_live = true });
    state.renewRelocatingOpaque(domain);
    try std.testing.expect(!state.borrowSelected(.{ .destination = 2, .receiver = 0, .region = domain.current }));
    state.observeCurrent(0, 0);
    try std.testing.expect(state.borrowSelected(.{ .destination = 2, .receiver = 0, .region = domain.current }));
    try std.testing.expect(!state.observation(1, 0).provesCurrent());
    try std.testing.expect(state.observation(2, 0).provesCurrent());
    try std.testing.expectEqual(Custody{ .current = true, .historical = true }, state.owner(domain.current, 1).*);
    try std.testing.expectEqual(Custody{}, state.owner(domain.historical, 1).*);
    try std.testing.expect(state.observation(domain.current, 1).provesCurrent());
}

/// A lowered graph of transfers with statically named destinations.
pub const Program = struct {
    pub const State = Slots;
    pub const Edge = struct {
        destination: usize,
        /// Obligations still execute on an edge that cannot continue.
        may_return: bool = true,
        operations: []const Slots.Transfer,
        guards: []const Slots.ChoiceFact = &.{},
    };

    pub const Failure = struct {
        block: usize,
        edge: usize,
        operation: usize,
    };

    allocator: std.mem.Allocator,
    edges_by_block: []const []const Edge,
    failure: ?*?Failure = null,
    cancellation: @import("finite_dataflow.zig").Cancellation = .{},

    /// Validate operands before publishing any header. The solver owns
    /// the initial allocation through publication or validation failure.
    pub fn solve(self: Program, headers: []?State, entry: usize, initial: State) !void {
        if (self.failure) |failure| failure.* = null;
        self.validate(headers, entry, initial.layout) catch |err| {
            self.release(initial);
            return err;
        };
        _ = try @import("finite_dataflow.zig").solve(Program, self.allocator, headers, entry, initial, self, self.cancellation);
        for (headers, self.edges_by_block, 0..) |header, edges, block_index| {
            const state = header orelse continue;
            try self.cancellation.check();
            for (edges, 0..) |edge, edge_index| {
                var last_check: ?usize = null;
                for (edge.operations, 0..) |op, index| {
                    if (op.requiresCheck()) last_check = index;
                }
                const last = last_check orelse continue;
                const scratch = try state.clone(self.allocator);
                defer self.release(scratch);
                if (!scratch.refineChoices(edge.guards)) continue;
                for (edge.operations[0 .. last + 1], 0..) |op, operation_index| {
                    op.apply(scratch, self.allocator) catch |err| {
                        if (err == error.UnprovedObservation or err == error.UnprovedAuthority) {
                            if (self.failure) |failure| failure.* = .{
                                .block = block_index,
                                .edge = edge_index,
                                .operation = operation_index,
                            };
                        }
                        return err;
                    };
                }
            }
        }
    }

    fn validate(self: Program, headers: []const ?State, entry: usize, layout: Slots.Layout) !void {
        if (headers.len != self.edges_by_block.len or entry >= headers.len) return error.InvalidFiniteGraph;
        for (headers) |header| if (header != null) return error.InvalidFiniteGraph;
        for (self.edges_by_block) |edges| for (edges) |edge| {
            if (edge.destination >= headers.len) return error.InvalidFiniteGraph;
            for (edge.guards) |guard| if (guard.test_index >= layout.choice_tests) return error.InvalidFiniteOperand;
            for (edge.operations) |operation|
                if (!operation.valid(layout)) return error.InvalidFiniteOperand;
        };
    }

    pub fn release(self: Program, state: State) void {
        state.deinit(self.allocator);
    }

    pub fn successors(self: Program, block: usize) []const Edge {
        return self.edges_by_block[block];
    }

    pub fn target(_: Program, edge: Edge) usize {
        return edge.destination;
    }

    pub fn transfer(self: Program, _: usize, edge: Edge, state: State) !?State {
        if (!edge.may_return) return null;
        const next = try state.clone(self.allocator);
        errdefer next.deinit(self.allocator);
        if (!next.refineChoices(edge.guards)) {
            self.release(next);
            return null;
        }
        for (edge.operations) |operation| try operation.propagate(next, self.allocator);
        return next;
    }

    pub fn include(_: Program, left: *State, right: State) error{}!void {
        left.include(right);
    }

    pub fn covers(_: Program, left: State, right: State) error{}!bool {
        return left.covers(right);
    }
};

test "safety finite authority preserves concurrent reference compatibility" {
    const a = std.testing.allocator;
    const state = try Slots.initEntry(a, .{ .slots = 1, .producers = 0, .receipt_sites = 1 });
    defer state.deinit(a);
    const lend: Slots.Transfer = .{ .suspend_access = .{ .slot = 0, .receipt_site = 0, .exclusive = true, .concurrent = true } };
    try lend.apply(state, a);
    const shared: Slots.Transfer = .{ .require_access = .{ .slot = 0, .mode = .write, .concurrent = true } };
    const ordinary: Slots.Transfer = .{ .require_access = .{ .slot = 0, .mode = .read } };
    try shared.apply(state, a);
    try std.testing.expectError(error.UnprovedAuthority, ordinary.apply(state, a));
}

test "safety finite summary accesses check all bound entry candidates before completion" {
    const facts = @import("facts.zig");
    const Resolver = struct {
        storage: []const facts.StorageIdentity,

        fn storageSlot(self: @This(), identity: facts.StorageIdentity, projections: []const facts.Projection) ?usize {
            if (projections.len != 0) return null;
            for (self.storage, 0..) |candidate, index| {
                if (candidate.eql(identity)) return index;
            }
            return null;
        }
    };
    const a = std.testing.allocator;
    const places = [_]facts.Place{ .{ .root = @enumFromInt(8) }, .{ .root = @enumFromInt(2) } };
    const resolver: Resolver = .{ .storage = &.{ .{ .place = places[0] }, .{ .place = places[1] } } };
    const summary: facts.SafetySummary = .{ .input_accesses = &.{.{
        .target = .{ .input_index = 0, .projections = &.{ .{ .field = 1 }, .dereference } },
        .mode = .write,
    }} };
    const value: facts.ValueFacts = .{ .mutation_places = &places, .reference_coverage_complete = true };
    const accesses = try Slots.lowerSummaryAccesses(a, .{
        .summary = &summary,
        .arguments = &.{.{ .fields = &.{.{ .index = 1, .value = &value }} }},
    }, resolver);
    defer a.free(accesses);
    try std.testing.expectEqual(@as(usize, 2), accesses.len);
    // Enumerate the runtime destination and the loaned place independently.
    // The abstract call must fail whenever one runtime choice could conflict.
    for ([_]?usize{ null, 0, 1 }) |loaned| {
        const state = try Slots.initEntry(a, .{ .slots = 2, .producers = 0, .receipt_sites = 1 });
        defer state.deinit(a);
        if (loaned) |slot| state.suspendAccess(slot, 0, false);
        var abstract_failure = false;
        var concrete_failure = false;
        for (places) |runtime_target| {
            if (loaned) |slot| concrete_failure = concrete_failure or runtime_target.eql(places[slot]);
        }
        for (accesses) |access| {
            access.apply(state, a) catch |err| {
                try std.testing.expectEqual(error.UnprovedAuthority, err);
                abstract_failure = true;
            };
        }
        try std.testing.expectEqual(concrete_failure, abstract_failure);
        state.completeCurrent(0);
        for (accesses) |access| try access.apply(state, a);
    }

    const incomplete: facts.ValueFacts = .{ .referenced_place = places[0], .reference_target_incomplete = true };
    try std.testing.expectError(error.UnresolvedFiniteAccess, Slots.lowerSummaryAccesses(a, .{
        .summary = &summary,
        .arguments = &.{.{ .fields = &.{.{ .index = 1, .value = &incomplete }} }},
    }, resolver));
    try std.testing.expectError(error.UnsupportedFiniteAccess, Slots.lowerSummaryAccesses(a, .{
        .summary = &.{ .unknown_access = true },
        .arguments = &.{},
    }, resolver));
}

test "safety finite lexical exit retires aliases and requires custody and loans to be discharged" {
    const a = std.testing.allocator;
    const state = try Slots.initEntry(a, .{ .slots = 2, .producers = 1, .receipt_sites = 1 });
    defer state.deinit(a);
    state.observeCurrent(0, 0);
    state.observeCurrent(1, 0);
    const end: Slots.Transfer = .{ .end_lexical_slot = .{ .slot = 0, .producer = 0 } };
    state.suspendAccess(0, 0, false);
    try std.testing.expectError(error.UnprovedObservation, end.apply(state, a));
    state.completeCurrent(0);
    state.owner(0, 0).current = true;
    try std.testing.expectError(error.UnprovedObservation, end.apply(state, a));
    state.owner(0, 0).current = false;
    try end.apply(state, a);
    try std.testing.expect(state.initialization[0].deinitialized);
    try std.testing.expect(state.observation(1, 0).current_ended);
}

test "safety finite selection lowering requires checked extent and initialized region evidence" {
    const facts = @import("facts.zig");
    const Resolver = struct {
        initialized: bool,

        fn initializedRegion(self: @This(), path: facts.InputPath, mode: Slots.Access) ?struct { receiver: usize, region: usize } {
            if (!self.initialized or path.input_index != 0 or mode != .read) return null;
            return .{ .receiver = 0, .region = 0 };
        }
    };
    var effect: facts.ValueEffect = .{ .reference_relation = .{
        .source = .{ .input_index = 0 },
        .grade = .backing,
    } };
    try std.testing.expectError(error.UnsupportedFiniteSelection, Slots.lowerSelection(effect, 1, .read, Resolver{ .initialized = true }));
    effect.reference_relation.?.grade = .checked_backing;
    try std.testing.expectError(error.UnresolvedFiniteSelection, Slots.lowerSelection(effect, 1, .read, Resolver{ .initialized = false }));
    const selection = try Slots.lowerSelection(effect, 1, .read, Resolver{ .initialized = true });
    const a = std.testing.allocator;
    const state = try Slots.initEntry(a, .{ .slots = 2, .producers = 1 });
    defer state.deinit(a);
    state.observeCurrent(0, 0);
    try selection.apply(state, a);
    try std.testing.expect(state.observation(1, 0).provesCurrent());
    state.age(0);
    try std.testing.expectError(error.UnprovedObservation, selection.apply(state, a));
}

test "safety finite guarded obligations are checked only on feasible edges" {
    const a = std.testing.allocator;
    const positive: Slots.ChoiceFact = .{ .test_index = 0, .matches = true };
    const negative: Slots.ChoiceFact = .{ .test_index = 0, .matches = false };
    const program: Program = .{
        .allocator = a,
        .edges_by_block = &.{
            &.{.{ .destination = 1, .operations = &.{.{ .set_choice = positive }} }},
            &.{
                .{ .destination = 1, .guards = &.{positive}, .operations = &.{} },
                .{ .destination = 2, .guards = &.{negative}, .operations = &.{.{
                    .select = .{ .receiver = 0, .destination = 1, .region = 0 },
                }} },
            },
            &.{},
        },
    };
    const initial = try Slots.initEntry(a, .{ .slots = 2, .producers = 1, .choice_tests = 1 });
    var states: [3]?Slots = @splat(null);
    defer for (states) |state| if (state) |owned| program.release(owned);
    try program.solve(&states, 0, initial);
    try std.testing.expectEqual(@as(u2, 1), states[1].?.choices[0]);
    try std.testing.expect(states[2] == null);
}

test "safety finite dataflow covers repeated owned element insertion and backing relocation" {
    const backing = 0;
    const element = 1;
    const receiver = 0;
    const saved = 1;
    const fresh = 2;
    const contents: Slots.OpaqueRows = .{ .producer = backing, .current = 3, .historical = 4 };
    const local_owner = 5;
    const backing_field = 6;
    const layout: Slots.Layout = .{ .slots = 7, .producers = 2, .opaque_rows = &.{contents} };
    const insert = [_]Slots.Transfer{
        .{ .establish_owner = .{ .slot = local_owner, .producer = element } },
        .{ .move_owner_to_opaque = .{ .source = local_owner, .receiver = receiver, .domain = contents } },
    };
    const relocate: []const Slots.Transfer = &.{
        .{ .relocate_backing = .{ .domain = contents, .receiver = receiver, .updated_fields = &.{backing_field}, .conditional = true } },
    };
    const domain: Program = .{
        .allocator = std.testing.allocator,
        .edges_by_block = &.{
            &.{.{ .destination = 2, .operations = &(insert ++ [_]Slots.Transfer{.{ .copy_reference = .{ .destination = saved, .source = backing_field, .definite = true } }}) }},
            &.{.{ .destination = 2, .operations = &insert }},
            &.{
                .{ .destination = 2, .operations = relocate },
                .{ .destination = 1, .operations = relocate },
                .{ .destination = 3, .operations = &.{.{ .select = .{ .destination = fresh, .receiver = receiver, .region = contents.current } }} },
            },
            &.{},
        },
    };
    const initial = try Slots.initEntry(domain.allocator, layout);
    initial.observeCurrent(receiver, backing);
    initial.observeCurrent(backing_field, backing);
    var headers: [4]?Slots = @splat(null);
    defer for (headers) |header| if (header) |state| domain.release(state);
    try domain.solve(&headers, 0, initial);

    for (headers, 0..) |header, block| {
        for (domain.successors(block)) |edge| {
            const incoming = (try domain.transfer(block, edge, header.?)).?;
            defer domain.release(incoming);
            try std.testing.expect(headers[edge.destination].?.covers(incoming));
        }
    }
    const after = headers[3].?;
    try std.testing.expectEqual(Custody{ .current = true, .historical = true }, after.owner(contents.current, element).*);
    try std.testing.expect(after.initialization[local_owner].moved);
    try std.testing.expectEqual(Custody{}, after.owner(local_owner, element).*);
    try std.testing.expect(after.observation(backing_field, backing).provesCurrent());
    try std.testing.expect(after.observation(fresh, backing).provesCurrent());
    try std.testing.expect(!after.observation(saved, backing).provesCurrent());
}

test "safety finite opaque element relocation preserves custody for remaining source elements" {
    const a = std.testing.allocator;
    const source: Slots.OpaqueRows = .{ .producer = 0, .current = 2, .historical = 3 };
    const destination: Slots.OpaqueRows = .{ .producer = 1, .current = 4, .historical = 5 };
    const state = try Slots.initEntry(a, .{ .slots = 6, .producers = 4, .opaque_rows = &.{ source, destination } });
    defer state.deinit(a);
    state.observeCurrent(0, 0);
    state.observeCurrent(1, 1);
    state.owner(source.current, 2).* = .{ .historical = true };
    state.retainOpaqueObservation(source, false, 3, .{ .current_live = true });
    const move: Slots.Transfer = .{ .retain_relocated_opaque_contents = .{
        .source = source,
        .source_receiver = 0,
        .destination = destination,
        .destination_receiver = 1,
    } };
    try move.apply(state, a);
    for ([_]Slots.OpaqueRows{ source, destination }) |domain| {
        try std.testing.expect(state.owner(domain.current, 2).historical);
        try std.testing.expect(state.observation(domain.current, 3).provesCurrent());
    }
    state.age(1);
    try std.testing.expectError(error.UnprovedObservation, move.apply(state, a));
}

test "safety finite opaque insertion consumes the lexical owner once" {
    const a = std.testing.allocator;
    const domain: Slots.OpaqueRows = .{ .producer = 0, .current = 2, .historical = 3 };
    const state = try Slots.initEntry(a, .{ .slots = 4, .producers = 3, .opaque_rows = &.{domain} });
    defer state.deinit(a);
    state.observeCurrent(0, 0);
    const create: Slots.Transfer = .{ .establish_owner = .{ .slot = 1, .producer = 1 } };
    const insert: Slots.Transfer = .{ .move_owner_to_opaque = .{ .source = 1, .receiver = 0, .domain = domain } };
    try create.apply(state, a);
    try std.testing.expectError(error.UnprovedObservation, create.apply(state, a));
    state.observationRow(1)[2] = .{ .current_live = true };
    try insert.apply(state, a);
    try std.testing.expectError(error.UnprovedObservation, insert.apply(state, a));
    try std.testing.expectEqual(Custody{}, state.owner(1, 1).*);
    try std.testing.expect(state.owner(domain.current, 1).current);
    try std.testing.expect(state.observation(domain.current, 2).provesCurrent());
}

test "safety finite relocation rejects stale receivers and self-dependent contents" {
    const a = std.testing.allocator;
    const domain: Slots.OpaqueRows = .{ .producer = 0, .current = 2, .historical = 3 };
    const state = try Slots.initEntry(a, .{ .slots = 4, .producers = 2, .opaque_rows = &.{domain} });
    defer state.deinit(a);
    const relocation: Slots.Transfer = .{ .relocate_backing = .{ .domain = domain, .receiver = 0 } };
    state.observeCurrent(0, 0);
    state.observeCurrent(1, 0);
    state.age(0);
    try std.testing.expectError(error.UnprovedObservation, relocation.apply(state, a));

    state.observeCurrent(0, 0);
    state.retainOpaqueObservation(domain, false, 0, .{ .current_live = true });
    try std.testing.expectError(error.UnprovedObservation, relocation.apply(state, a));

    state.emptyCurrentOpaque(domain);
    state.observationRow(0)[1] = .{ .current_live = true };
    try relocation.apply(state, a);
    try std.testing.expect(state.observation(0, 0).provesCurrent());
    try std.testing.expect(state.observation(0, 1).provesCurrent());
    try std.testing.expect(!state.observation(1, 0).provesCurrent());
}

test "safety finite layouts reject overlapping opaque domain rows" {
    const a = std.testing.allocator;
    try std.testing.expectError(error.InvalidOpaqueLayout, Slots.init(a, .{
        .slots = 3,
        .producers = 2,
        .opaque_rows = &.{
            .{ .producer = 0, .current = 0, .historical = 1 },
            .{ .producer = 1, .current = 2, .historical = 0 },
        },
    }));
}

test "safety finite symbolic writes preserve both targets of a possible update" {
    const a = std.testing.allocator;
    const state = try Slots.init(a, .{ .slots = 3, .producers = 2 });
    defer state.deinit(a);
    state.observeCurrent(0, 0);
    state.observeCurrent(1, 1);
    try (Slots.Transfer{ .copy_reference = .{ .destination = 2, .source = 0, .definite = true } }).apply(state, a);
    try (Slots.Transfer{ .copy_reference = .{ .destination = 2, .source = 1, .definite = false } }).apply(state, a);
    try std.testing.expect(state.observation(2, 0).provesCurrent());
    try std.testing.expect(state.observation(2, 1).provesCurrent());
    state.age(0);
    try std.testing.expect(!state.borrowSelected(.{ .destination = 0, .receiver = 2, .region = 2 }));
    state.writeReference(2, 1, true);
    try std.testing.expectEqual(Observation{}, state.observation(2, 0));
    try std.testing.expect(state.borrowSelected(.{ .destination = 0, .receiver = 2, .region = 2 }));
}

test "safety finite authority retains historical loans independently of validity" {
    const a = std.testing.allocator;
    const before = try Slots.init(a, .{ .slots = 2, .producers = 1, .receipt_sites = 1 });
    defer before.deinit(a);
    before.observeCurrent(0, 0);
    const state = try before.clone(a);
    defer state.deinit(a);
    try (Slots.Transfer{ .suspend_access = .{ .slot = 0, .receipt_site = 0, .exclusive = false } }).apply(state, a);
    try (Slots.Transfer{ .start_execution = 0 }).apply(state, a);
    state.suspendAccess(1, 0, true);
    try std.testing.expect(state.accessSuspended(1, .read));
    const selection: Slots.Selection = .{ .destination = 1, .receiver = 0, .region = 1 };
    try std.testing.expectError(error.UnprovedObservation, (Slots.Transfer{ .select = selection }).apply(state, a));
    try (Slots.Transfer{ .complete_execution = 0 }).apply(state, a);
    try std.testing.expect(!state.accessSuspended(1, .read));
    try (Slots.Transfer{ .select = selection }).apply(state, a);
    try std.testing.expect(!state.borrowSelected(.{ .destination = 1, .receiver = 0, .region = 0, .mode = .write }));
    try std.testing.expect(!state.accessSuspended(0, .read));
    try std.testing.expect(state.accessSuspended(0, .write));
    try std.testing.expect(state.observation(0, 0).provesCurrent());
    state.suspendAccess(1, 0, true);
    state.age(0);
    state.completeCurrent(0);
    try std.testing.expect(!state.accessSuspended(1, .read));
    try std.testing.expect(state.accessSuspended(0, .write));
    try std.testing.expect(!before.covers(state));
    before.include(state);
    try std.testing.expect(before.covers(state));
}

test "safety finite joins keep initialized references without observations" {
    const a = std.testing.allocator;
    const tracked = try Slots.init(a, .{ .slots = 2, .producers = 1 });
    defer tracked.deinit(a);
    const unknown = try Slots.init(a, tracked.layout);
    defer unknown.deinit(a);
    tracked.observeCurrent(0, 0);
    unknown.writeUnobservedReference(0);
    try std.testing.expect(!tracked.covers(unknown));
    tracked.include(unknown);
    try std.testing.expect(tracked.covers(unknown));
    try std.testing.expect(tracked.initialization[0].definitelyInitialized());
    try std.testing.expect(!tracked.borrowSelected(.{ .destination = 1, .receiver = 0, .region = 0 }));
    tracked.observeCurrent(0, 0);
    try std.testing.expect(tracked.borrowSelected(.{ .destination = 1, .receiver = 0, .region = 0 }));
}

test "safety finite solver propagates through a long loop-carried reference chain" {
    const a = std.testing.allocator;
    const length = 32;
    const initial = try Slots.initEntry(a, .{ .slots = length, .producers = 1 });
    initial.observeCurrent(0, 0);
    var writes: [length - 1]Slots.Transfer = undefined;
    for (&writes, 0..) |*write, index| {
        const destination = length - 1 - index;
        write.* = .{ .copy_reference = .{ .destination = destination, .source = destination - 1, .definite = true } };
    }
    const edges = [_]Program.Edge{.{ .destination = 0, .operations = &writes }};
    const program: Program = .{ .allocator = a, .edges_by_block = &.{&edges} };
    var headers: [1]?Slots = @splat(null);
    defer if (headers[0]) |header| program.release(header);
    try program.solve(&headers, 0, initial);
    const header = headers[0].?;
    try std.testing.expect(header.observation(length - 1, 0).provesCurrent());
    try std.testing.expect(!header.initialization[length - 1].definitelyInitialized());
    const incoming = (try program.transfer(0, edges[0], header)).?;
    defer program.release(incoming);
    try std.testing.expect(header.covers(incoming));
}

test "safety finite summary reference outputs use the same entry snapshot" {
    const a = std.testing.allocator;
    const state = try Slots.initEntry(a, .{ .slots = 2, .producers = 2 });
    defer state.deinit(a);
    state.observeCurrent(0, 0);
    state.observeCurrent(1, 1);
    try (Slots.Transfer{ .reference_post_states = &.{
        .{ .destination = 0, .source = 1, .definite = true },
        .{ .destination = 1, .source = 0, .definite = true },
    } }).apply(state, a);
    try std.testing.expect(state.observation(0, 1).provesCurrent());
    try std.testing.expect(state.observation(1, 0).provesCurrent());
    try std.testing.expectEqual(Observation{}, state.observation(1, 1));
}

test "safety finite whole-container cleanup discharges only the current backing" {
    const a = std.testing.allocator;
    const domain: Slots.OpaqueRows = .{ .producer = 0, .current = 2, .historical = 3 };
    const state = try Slots.initEntry(a, .{ .slots = 4, .producers = 2, .opaque_rows = &.{domain} });
    defer state.deinit(a);
    state.owner(domain.historical, 1).historical = true;
    state.owner(domain.current, 1).* = .{ .current = true, .historical = true };
    state.retainOpaqueObservation(domain, false, 1, .{ .current_live = true });
    state.observeCurrent(0, 0);
    state.observeCurrent(1, 1);
    try (Slots.Transfer{ .destroy_opaque_contents = domain }).apply(state, a);
    try std.testing.expectEqual(Custody{}, state.owner(domain.current, 1).*);
    try std.testing.expect(state.owner(domain.historical, 1).historical);
    try std.testing.expectEqual(Observation{}, state.observation(domain.current, 1));
    try std.testing.expectEqual(Observation{ .current_ended = true }, state.observation(0, 0));
    try std.testing.expectEqual(Observation{ .current_live = true, .current_ended = true }, state.observation(1, 1));
}

test "safety finite extraction keeps other historical element owners" {
    const a = std.testing.allocator;
    const domain: Slots.OpaqueRows = .{ .producer = 0, .current = 2, .historical = 3 };
    const state = try Slots.initEntry(a, .{ .slots = 4, .producers = 4, .opaque_rows = &.{domain} });
    defer state.deinit(a);
    state.observeCurrent(0, 0);
    state.owner(domain.current, 1).historical = true;
    state.retainOpaqueObservation(domain, false, 3, .{ .current_live = true });
    try (Slots.Transfer{ .extract_opaque_element = .{
        .selection = .{ .destination = 1, .receiver = 0, .region = domain.current, .mode = .write },
        .domain = domain,
        .result_producer = 2,
    } }).apply(state, a);
    try std.testing.expect(state.owner(domain.current, 1).historical);
    try std.testing.expect(state.owner(1, 2).current);
    try std.testing.expect(state.observation(1, 2).provesCurrent());
    try std.testing.expect(state.observation(1, 3).provesCurrent());
    try std.testing.expect(!state.observation(0, 0).provesCurrent());
}

test "safety finite program rejects operands outside the frozen layout" {
    const a = std.testing.allocator;
    const state = try Slots.initEntry(a, .{ .slots = 1, .producers = 1 });
    const program: Program = .{
        .allocator = a,
        .edges_by_block = &.{&.{.{ .destination = 0, .operations = &.{.{ .produce = 1 }} }}},
    };
    var headers: [1]?Slots = @splat(null);
    try std.testing.expectError(error.InvalidFiniteOperand, program.solve(&headers, 0, state));
    try std.testing.expectEqual(null, headers[0]);
}

test "safety finite access restrictions follow symmetric nontransitive storage overlap" {
    const a = std.testing.allocator;
    const state = try Slots.init(a, .{
        .slots = 3,
        .producers = 0,
        .receipt_sites = 1,
        .overlaps = &.{ .{ 0, 1 }, .{ 0, 2 } },
    });
    defer state.deinit(a);
    state.suspendAccess(1, 0, true);
    try std.testing.expect(state.accessSuspended(0, .read));
    try std.testing.expect(!state.accessSuspended(2, .write));
    state.suspendAccess(0, 0, false);
    try std.testing.expect(state.accessSuspended(2, .write));
    try std.testing.expect(!state.accessSuspended(2, .read));
}

test "safety finite overlap does not infer disjointness from unresolved storage" {
    const a = std.testing.allocator;
    const graph: @import("../global/graph.zig").GlobalSemanticGraph = .{};
    const identities: []const @import("facts.zig").StorageIdentity = &.{
        .{ .place = .{ .root = @enumFromInt(0) } },
        .{ .place = .{ .root = @enumFromInt(1) } },
        .{ .symbolic = @enumFromInt(0) },
        .{ .symbolic = @enumFromInt(1) },
        .{ .place = .{ .root = @enumFromInt(2), .projections = &.{.dereference} } },
        .{ .place = .{ .root = @enumFromInt(0), .projections = &.{.{ .field = 0 }} } },
    };
    const overlaps = try storageOverlaps(a, &graph, identities);
    defer overlaps.deinit(a);
    try std.testing.expectEqualSlices([2]usize, &.{.{ 0, 5 }}, overlaps.pairs);
    try std.testing.expectEqualSlices(usize, &.{ 2, 3, 4 }, overlaps.unknown);
    const state = try Slots.init(a, .{
        .slots = identities.len,
        .producers = 0,
        .receipt_sites = 1,
        .overlaps = overlaps.pairs,
        .unknown_overlaps = overlaps.unknown,
    });
    defer state.deinit(a);
    state.suspendAccess(0, 0, true);
    try std.testing.expect(state.accessSuspended(2, .read));
    try std.testing.expect(state.accessSuspended(4, .read));
    try std.testing.expect(state.accessSuspended(5, .read));
    try std.testing.expect(!state.accessSuspended(1, .write));
    state.suspendAccess(3, 0, false);
    try std.testing.expect(state.accessSuspended(1, .write));
    try std.testing.expect(!state.accessSuspended(1, .read));
}

test "safety finite solver checks selection after a backedge invalidates its receiver" {
    const a = std.testing.allocator;
    const initial = try Slots.initEntry(a, .{ .slots = 2, .producers = 1 });
    initial.observeCurrent(0, 0);
    var failure: ?Program.Failure = null;
    const program: Program = .{ .allocator = a, .failure = &failure, .edges_by_block = &.{
        &.{.{ .destination = 1, .operations = &.{.{ .select = .{ .destination = 1, .receiver = 0, .region = 0 } }} }},
        &.{.{ .destination = 0, .operations = &.{.{ .produce = 0 }} }},
    } };
    var headers: [2]?Slots = @splat(null);
    defer for (headers) |header| if (header) |state| program.release(state);
    try std.testing.expectError(error.UnprovedObservation, program.solve(&headers, 0, initial));
    try std.testing.expectEqual(Program.Failure{ .block = 0, .edge = 0, .operation = 0 }, failure.?);
    try std.testing.expect(headers[1].?.observation(1, 0).historical);
}

test "safety finite post-values preserve alternatives for an aliased destination" {
    const a = std.testing.allocator;
    const state = try Slots.initEntry(a, .{ .slots = 3, .producers = 3 });
    defer state.deinit(a);
    for (0..3) |slot| state.observeCurrent(slot, slot);
    try state.applyReferencePostStates(a, &.{
        .{ .destination = 0, .source = 1, .definite = false },
        .{ .destination = 0, .source = 2, .definite = true },
    });
    try std.testing.expectEqual(Observation{}, state.observation(0, 0));
    try std.testing.expect(state.observation(0, 1).provesCurrent());
    try std.testing.expect(state.observation(0, 2).provesCurrent());
}

test "safety finite writes to possible destinations retain each entry alternative" {
    const a = std.testing.allocator;
    const state = try Slots.initEntry(a, .{ .slots = 3, .producers = 3 });
    defer state.deinit(a);
    for (0..3) |slot| state.observeCurrent(slot, slot);
    const op: Slots.Transfer = .{ .copy_reference_to_candidates = .{ .source = 0, .destinations = &.{ 1, 0, 2 } } };
    try std.testing.expect(op.valid(state.layout));
    try op.apply(state, a);
    for (0..3) |slot| {
        try std.testing.expect(state.observation(slot, slot).provesCurrent());
        try std.testing.expect(state.observation(slot, 0).provesCurrent());
    }
    try std.testing.expectEqual(Observation{}, state.observation(0, 1));
}

test "safety finite selection checks hidden obligations independently of the receiver" {
    const a = std.testing.allocator;
    const domain: Slots.OpaqueRows = .{ .producer = 0, .current = 2, .historical = 3 };
    const state = try Slots.initEntry(a, .{ .slots = 4, .producers = 2, .opaque_rows = &.{domain} });
    defer state.deinit(a);
    state.observeCurrent(0, 0);
    state.retainOpaqueObservation(domain, false, 1, .{ .current_live = true });
    const select: Slots.Selection = .{ .destination = 1, .receiver = 0, .region = domain.current };
    try std.testing.expect(state.borrowSelected(select));
    try std.testing.expect(state.observation(1, 1).provesCurrent());
    state.age(1);
    try std.testing.expect(state.observation(1, 1).historical);
    try std.testing.expect(!state.borrowSelected(.{ .destination = 0, .receiver = 1, .region = 1 }));
    try std.testing.expect(state.observation(0, 0).provesCurrent());
    try std.testing.expect(!state.borrowSelected(select));
}

test "safety finite cancellation leaves snapshots owned by the caller" {
    const a = std.testing.allocator;
    const state = try Slots.initEntry(a, .{ .slots = 1, .producers = 0 });
    const cancel = struct {
        fn check(_: ?*const anyopaque) bool {
            return true;
        }
    }.check;
    const program: Program = .{
        .allocator = a,
        .edges_by_block = &.{ &.{.{ .destination = 1, .operations = &.{} }}, &.{} },
        .cancellation = .{ .is_cancelled = cancel },
    };
    var headers: [2]?Slots = @splat(null);
    defer for (headers) |header| if (header) |snapshot| program.release(snapshot);
    try std.testing.expectError(error.Cancelled, program.solve(&headers, 0, state));
    try std.testing.expect(headers[0] != null);
    try std.testing.expect(headers[1] == null);
}

test "safety finite summary lowering copies both reference slots from entry" {
    const facts = @import("facts.zig");
    const a = std.testing.allocator;
    const Resolver = struct {
        fn referenceSlot(_: @This(), path: facts.InputPath) ?struct { slot: usize, singleton: bool } {
            if (path.projections.len != 0 or path.storage_domain != null or path.input_index > 1) return null;
            return .{ .slot = path.input_index, .singleton = true };
        }
    };
    const first: facts.InputPath = .{ .input_index = 0 };
    const second: facts.InputPath = .{ .input_index = 1 };
    var posts = [_]facts.PlacePostState{
        .{ .target = first, .initialization = .definite, .initializedness = .initialized, .value = .{ .input_place_values = &.{second} } },
        .{ .target = second, .initialization = .definite, .initializedness = .initialized, .value = .{ .input_place_values = &.{first} } },
    };
    const writes = try Slots.lowerReferencePostStates(a, &posts, Resolver{});
    defer a.free(writes);
    const state = try Slots.initEntry(a, .{ .slots = 2, .producers = 2 });
    defer state.deinit(a);
    state.observeCurrent(0, 0);
    state.observeCurrent(1, 1);
    try (Slots.Transfer{ .reference_post_states = writes }).apply(state, a);
    try std.testing.expect(state.observation(0, 1).provesCurrent());
    try std.testing.expect(state.observation(1, 0).provesCurrent());
    try std.testing.expectEqual(Observation{}, state.observation(1, 1));

    posts[0].refreshes_storage_generation = true;
    try std.testing.expectError(error.UnsupportedFinitePostState, Slots.lowerReferencePostStates(a, &posts, Resolver{}));
    posts[0].refreshes_storage_generation = false;
    posts[0].reference_targets = &.{second};
    try std.testing.expectError(error.UnsupportedFinitePostState, Slots.lowerReferencePostStates(a, &posts, Resolver{}));
}

test "safety finite reference targets cover both branch outcomes independently of observations" {
    const a = std.testing.allocator;
    const layout: Slots.Layout = .{ .slots = 4, .producers = 1, .receipt_sites = 1, .reference_regions = &.{ 2, 3 } };
    const first = try Slots.initEntry(a, layout);
    defer first.deinit(a);
    const second = try Slots.initEntry(a, layout);
    defer second.deinit(a);
    try first.observeReference(0, 0, 2);
    try second.observeReference(0, 0, 3);
    try first.observeReference(1, 0, 2);
    try second.observeReference(1, 0, 2);

    const read: Slots.Transfer = .{ .require_reference_access = .{ .slot = 0 } };
    const replace: Slots.Transfer = .{ .copy_reference = .{ .destination = 0, .source = 1, .definite = true } };
    for ([_]?usize{ null, 2, 3 }) |loan| {
        const joined = try first.clone(a);
        defer joined.deinit(a);
        try std.testing.expect(!joined.covers(second));
        joined.include(second);
        try std.testing.expect(joined.covers(first) and joined.covers(second));
        if (loan) |region| {
            joined.suspendAccess(region, 0, true);
            try std.testing.expectError(error.UnprovedObservation, read.apply(joined, a));
        } else try read.apply(joined, a);

        try replace.apply(joined, a);
        if (loan == 2) {
            try std.testing.expectError(error.UnprovedObservation, read.apply(joined, a));
        } else try read.apply(joined, a);
    }

    second.observeCurrent(0, 0);
    first.include(second);
    try std.testing.expectError(error.UnprovedObservation, read.apply(first, a));
}

test "safety finite indirect reference stores update every possible destination weakly" {
    const a = std.testing.allocator;
    const layout: Slots.Layout = .{
        .slots = 7,
        .producers = 2,
        .receipt_sites = 1,
        .reference_regions = &.{ 2, 3, 4, 5, 6 },
    };
    const first = try Slots.initEntry(a, layout);
    defer first.deinit(a);
    try first.observeReference(0, 0, 2);
    try first.observeReference(1, 1, 6);
    try first.observeReference(2, 0, 4);
    try first.observeReference(3, 0, 5);
    const second = try first.clone(a);
    defer second.deinit(a);
    try second.observeReference(0, 0, 3);

    const store: Slots.Transfer = .{ .store_reference = .{ .address = 0, .source = 1 } };
    const joined = try first.clone(a);
    defer joined.deinit(a);
    joined.include(second);
    try store.apply(joined, a);
    try store.apply(first, a);
    try store.apply(second, a);
    try std.testing.expect(joined.covers(first) and joined.covers(second));
    var exact = first.knownTargets(2).?;
    try std.testing.expectEqual(@as(?usize, 6), exact.next());
    try std.testing.expectEqual(@as(?usize, null), exact.next());
    var possible = joined.knownTargets(2).?;
    try std.testing.expectEqual(@as(?usize, 4), possible.next());
    try std.testing.expectEqual(@as(?usize, 6), possible.next());
    try std.testing.expectEqual(@as(?usize, null), possible.next());

    joined.suspendAccess(3, 0, false);
    try std.testing.expectError(error.UnprovedObservation, store.apply(joined, a));
}

test "safety nonreturning edges still validate obligations before terminating" {
    const a = std.testing.allocator;
    const program: Program = .{ .allocator = a, .edges_by_block = &.{
        &.{.{
            .destination = 1,
            .may_return = false,
            .operations = &.{.{ .require_initialized = 0 }},
        }},
        &.{},
    } };
    for ([_]bool{ false, true }) |initialized| {
        const entry = try Slots.initEntry(a, .{ .slots = 1, .producers = 0 });
        if (initialized) entry.initialization[0] = .{ .initialized = true };
        var headers: [2]?Slots = @splat(null);
        defer for (headers) |header| if (header) |state| state.deinit(a);
        const result = program.solve(&headers, 0, entry);
        if (initialized) {
            try result;
        } else {
            try std.testing.expectError(error.UnprovedObservation, result);
        }
        try std.testing.expect(headers[1] == null);
    }
}

test "safety relocation outcomes preserve the old observation only on failure" {
    const a = std.testing.allocator;
    const backing: Slots.OpaqueRows = .{ .producer = 0, .current = 3, .historical = 4 };
    const layout: Slots.Layout = .{ .slots = 5, .producers = 2, .opaque_rows = &.{backing} };
    const relocate: Slots.Transfer = .{ .relocate_backing = .{ .domain = backing, .receiver = 0 } };
    const use_saved: Slots.Transfer = .{ .select = .{ .receiver = 1, .region = backing.current, .destination = 2 } };
    for ([_]bool{ false, true }) |use_after_success| {
        const inspect: []const Slots.Transfer = &.{use_saved};
        const program: Program = .{ .allocator = a, .edges_by_block = &.{
            &.{
                .{ .destination = 1, .operations = &.{relocate} },
                .{ .destination = 2, .operations = &.{} },
            },
            &.{.{ .destination = 3, .operations = if (use_after_success) inspect else &.{} }},
            &.{.{ .destination = 3, .operations = inspect }},
            &.{},
        } };
        const initial = try Slots.initEntry(a, layout);
        initial.observeCurrent(0, 0);
        initial.observeCurrent(1, 0);
        initial.owner(backing.current, 1).current = true;
        var headers: [4]?Slots = @splat(null);
        defer for (headers) |header| if (header) |state| state.deinit(a);
        const solved = program.solve(&headers, 0, initial);
        if (use_after_success) {
            try std.testing.expectError(error.UnprovedObservation, solved);
        } else {
            try solved;
        }
        for ([_]bool{ true, false }, headers[1..3]) |moved, header| {
            const state = header.?;
            try std.testing.expectEqual(!moved, state.observation(1, 0).provesCurrent());
            try std.testing.expect(state.observation(0, 0).provesCurrent());
            try std.testing.expect(state.owner(backing.current, 1).current);
        }
    }
}

test "safety finite possible invalidation covers both alias choices without moving custody" {
    const a = std.testing.allocator;
    const layout: Slots.Layout = .{ .slots = 3, .producers = 2 };
    const entry = try Slots.initEntry(a, layout);
    defer entry.deinit(a);
    entry.observeCurrent(0, 0);
    entry.observeCurrent(1, 1);
    entry.owner(2, 1).current = true;
    const expected = try entry.clone(a);
    defer expected.deinit(a);
    const aliased = try entry.clone(a);
    defer aliased.deinit(a);
    const exact: Slots.Transfer = .{ .invalidate_observations = .{ .producer = 1, .definite = true } };
    try exact.apply(aliased, a);
    expected.include(aliased);
    const weak: Slots.Transfer = .{ .invalidate_observations = .{ .producer = 1, .definite = false } };
    try weak.apply(entry, a);
    try std.testing.expect(entry.covers(expected) and expected.covers(entry));
    try std.testing.expect(entry.observation(0, 0).provesCurrent());
    try std.testing.expect(!entry.observation(1, 1).provesCurrent());
    try std.testing.expect(entry.owner(2, 1).current);
}

test "safety finite invalidation binds the selected outcome to caller producers" {
    const facts = @import("facts.zig");
    const enclosing: facts.Place = .{ .root = @enumFromInt(42) };
    const storage: facts.Place = .{ .root = enclosing.root, .projections = &.{.{ .field = 2 }} };
    const producers: []const Slots.ProducerStorage = &.{
        .{ .producer = 0, .storage = .{ .place = enclosing } },
        .{ .producer = 1, .storage = .{ .place = storage } },
        .{ .producer = 2, .storage = .{ .place = .{ .root = @enumFromInt(43) } } },
    };
    const graph: @import("../global/graph.zig").GlobalSemanticGraph = .{};
    const a = std.testing.allocator;
    const intermediate: facts.Place = .{ .root = @enumFromInt(44) };
    const handle: facts.ValueFacts = .{ .domains = &.{.{ .domain_index = 7, .storages = &.{storage}, .traversals = &.{.{ .slot = intermediate, .target = storage }} }} };
    const summary: facts.SafetySummary = .{};
    const success = summary.outcomeEffects(.{
        .output_index = 0,
        .variant_index = 0,
        .input_post_states = &.{},
        .invalidated_domains = &.{.{ .path = .{ .input_index = 0, .projections = &.{.{ .field = 2 }} }, .domain_index = 7 }},
    });
    const arguments: []const facts.ValueFacts = &.{.{ .fields = &.{.{ .index = 2, .value = &handle }} }};
    const state = try Slots.initEntry(a, .{ .slots = 5, .producers = 4, .reference_regions = &.{1} });
    defer state.deinit(a);
    state.observeCurrent(0, 0);
    state.observeCurrent(1, 1);
    state.observeCurrent(2, 2);
    try state.observeReference(3, 3, 1);
    state.initialization[4] = .{ .initialized = true };
    const resolver: Slots.DomainFrame = .{
        .state = state,
        .identities = &.{ .{ .place = enclosing }, .{ .place = storage }, producers[2].storage, .{ .place = intermediate }, null },
        .handles = &.{.{ .route = .{ .input_index = 0, .projections = &.{.{ .field = 2 }} }, .slot = 4 }},
    };
    const no_change = try Slots.lowerInvalidations(a, &graph, .{ .summary = &summary, .arguments = arguments }, producers, resolver);
    defer a.free(no_change);
    try std.testing.expectEqual(@as(usize, 0), no_change.len);
    var wrong_handle = resolver;
    wrong_handle.handles = &.{.{ .route = .{ .input_index = 0, .projections = &.{.{ .field = 3 }} }, .slot = 4 }};
    try std.testing.expectError(error.UnresolvedFiniteInvalidation, Slots.lowerInvalidations(a, &graph, .{
        .summary = &success,
        .arguments = arguments,
    }, producers, wrong_handle));
    try std.testing.expect(state.observation(1, 1).provesCurrent());
    const changes = try Slots.lowerInvalidations(a, &graph, .{ .summary = &success, .arguments = arguments }, producers, resolver);
    defer a.free(changes);
    for (changes) |change| try change.apply(state, a);
    try std.testing.expect(state.observation(0, 0).current_live);
    try std.testing.expect(state.observation(0, 0).current_ended);
    try std.testing.expect(!state.observation(1, 1).current_live);
    try std.testing.expect(state.observation(1, 1).current_ended);
    try std.testing.expect(state.observation(2, 2).provesCurrent());
    try std.testing.expectError(error.UnresolvedFiniteInvalidation, Slots.lowerInvalidations(a, &graph, .{
        .summary = &success,
        .arguments = &.{.{}},
    }, producers, resolver));
}

test "safety finite domain traversal rejects a retargeted or expired intermediate" {
    const facts = @import("facts.zig");
    const a = std.testing.allocator;
    const state = try Slots.initEntry(a, .{ .slots = 4, .producers = 2, .receipt_sites = 1, .reference_regions = &.{ 2, 3 } });
    defer state.deinit(a);
    const field: facts.Place = .{ .root = @enumFromInt(1) };
    const selected: facts.Place = .{ .root = @enumFromInt(2) };
    const other: facts.Place = .{ .root = @enumFromInt(3) };
    const frame: Slots.DomainFrame = .{ .state = state, .identities = &.{ null, .{ .place = field }, .{ .place = selected }, .{ .place = other } }, .handles = &.{.{ .route = .{ .input_index = 0 }, .slot = 0 }} };
    const captured: @import("summary_view.zig").Call.CapturedDomain = .{
        .route = .{ .input_index = 0, .storage_domain = 0 },
        .handle = .{},
        .mapping = .{
            .domain_index = 0,
            .storages = &.{selected},
            .traversals = &.{.{ .slot = field, .target = selected }},
        },
    };
    state.initialization[0] = .{ .initialized = true };
    try state.observeReference(1, 0, 2);
    try std.testing.expect(frame.checksInvalidation(captured));
    state.suspendAccess(2, 0, false);
    try std.testing.expect(!frame.checksInvalidation(captured));
    state.completeCurrent(0);
    state.age(0);
    try std.testing.expect(!frame.checksInvalidation(captured));
    try state.observeReference(1, 1, 3);
    try std.testing.expect(!frame.checksInvalidation(captured));
}

test "safety symbolic domain invalidation preserves possible aliases and checks their loans" {
    const facts = @import("facts.zig");
    const a = std.testing.allocator;
    const identity: facts.SymbolicPointeeId = @enumFromInt(12);
    const other: facts.SymbolicPointeeId = @enumFromInt(13);
    const state = try Slots.initEntry(a, .{ .slots = 3, .producers = 2, .receipt_sites = 1, .unknown_overlaps = &.{ 1, 2 } });
    defer state.deinit(a);
    state.initialization[0] = .{ .initialized = true };
    state.observeCurrent(1, 0);
    state.observeCurrent(2, 1);
    const frame: Slots.DomainFrame = .{
        .state = state,
        .identities = &.{ null, .{ .symbolic = identity }, .{ .symbolic = other } },
        .handles = &.{.{ .route = .{ .input_index = 0 }, .slot = 0 }},
    };
    const summary: facts.SafetySummary = .{
        .invalidated_domains = &.{.{ .path = .{ .input_index = 0 }, .domain_index = 1 }},
    };
    const call: @import("summary_view.zig").Call = .{
        .summary = &summary,
        .arguments = &.{.{ .domains = &.{.{ .domain_index = 1, .storages = &.{}, .symbolic_pointees = &.{identity} }} }},
    };
    const producers: []const Slots.ProducerStorage = &.{
        .{ .producer = 0, .storage = .{ .symbolic = identity } },
        .{ .producer = 1, .storage = .{ .symbolic = other } },
    };
    const graph: @import("../global/graph.zig").GlobalSemanticGraph = .{};
    state.suspendAccess(2, 0, false);
    try std.testing.expectError(error.UnresolvedFiniteInvalidation, Slots.lowerInvalidations(a, &graph, call, producers, frame));
    state.completeCurrent(0);
    const alternatives: @import("summary_view.zig").Call = .{
        .summary = &summary,
        .arguments = &.{.{ .domains = &.{.{
            .domain_index = 1,
            .storages = &.{},
            .symbolic_pointees = &.{ identity, other },
        }} }},
    };
    const joined = try state.clone(a);
    defer joined.deinit(a);
    const alternative_effects = try Slots.lowerInvalidations(a, &graph, alternatives, producers, frame);
    defer a.free(alternative_effects);
    for (alternative_effects) |effect| try effect.apply(joined, a);

    // Enumerate which input is selected and whether the two inputs alias.
    for (0..2) |selected| {
        for ([_]bool{ false, true }) |alias| {
            const concrete = try state.clone(a);
            defer concrete.deinit(a);
            for (0..2) |producer| {
                if (alias or selected == producer) concrete.retireObservations(producer, true);
            }
            try std.testing.expect(joined.covers(concrete));
        }
    }
    for (0..2) |producer| {
        try std.testing.expectEqual(
            Observation{ .current_live = true, .current_ended = true },
            joined.observation(producer + 1, producer),
        );
    }
    const effects = try Slots.lowerInvalidations(a, &graph, call, producers, frame);
    defer a.free(effects);
    for (effects) |effect| try effect.apply(state, a);
    try std.testing.expectEqual(Observation{ .current_ended = true }, state.observation(1, 0));
    try std.testing.expectEqual(Observation{ .current_live = true, .current_ended = true }, state.observation(2, 1));
}
