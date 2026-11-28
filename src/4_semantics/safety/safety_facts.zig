const std = @import("std");
const place = @import("place.zig");
const value_state = @import("value_state.zig");

pub const ValidityRootId = enum(u32) { _ };
pub const RootProducerId = enum(u32) { _ };
/// Acquisition authorization shared by known address aliases. Ordinary moves
/// consume an AcquiredStorage binding, but an integer inspected before that
/// move can remain in another binding or cross a summary boundary. Those
/// aliases must observe the same establishment consumption independently of
/// their own Place state and of the established region's temporal lifetime.
pub const StorageCapabilityId = enum(u32) { _ };

pub const ValidityRoot = struct {
    id: ValidityRootId,
    /// Sparse branch trackers leave other branches' identities absent.
    present: bool = true,
    state: enum { alive, conditional, maybe_alive, dead } = .alive,
    owned_resource: bool = false,
    /// A history root can represent several instances on the same path.
    /// Its identity alone authenticates neither an observation nor cleanup.
    summarized_instances: bool = false,
    /// Static origin only. Repeated executions still establish distinct roots.
    producer: ?RootProducerId = null,
    /// One unresolved call may refine this generation. Zero means no proof;
    /// joins and independent calls erase the proof rather than combine guards.
    outcome_guard: u64 = 0,
    /// Latest possible retirement in this proof's shared namespace.
    retirement_mark: u32 = 1,
};

pub const ValidityDependency = struct {
    root: ValidityRootId,
    /// A nonzero mark requires a proof on every path selecting this root.
    retirement_mark: u32 = 0,
};

pub const ValidityRootEstablishment = union(enum) {
    fresh,
    inherit: ValidityRootId,
};

/// Symbolic path rooted at a function input. This representation deliberately
/// contains no Module/Global binding identity so summaries can cross graph
/// boundaries and be instantiated by the indexed safety checker.
pub const InputPath = struct {
    input_index: u32,
    projections: []const place.Projection = &.{},
    /// Opaque effects may select a named domain after projecting the receiver.
    /// This is a symbolic storage identity, never a physical Place projection.
    storage_domain: ?u32 = null,

    pub fn eql(left: InputPath, right: InputPath) bool {
        if (left.input_index != right.input_index or left.storage_domain != right.storage_domain or
            left.projections.len != right.projections.len) return false;
        for (left.projections, right.projections) |a, b| if (!a.eql(b)) return false;
        return true;
    }
};

/// Logical selection distinguishes a region from a physical field of its
/// handle. This vocabulary is shared with symbolic storage observations.
pub const StorageSelector = union(enum) {
    projection: place.Projection,
    domain: u32,

    pub fn eql(self: StorageSelector, other: StorageSelector) bool {
        if (std.meta.activeTag(self) != std.meta.activeTag(other)) return false;
        return switch (self) {
            .projection => |projection| projection.eql(other.projection),
            .domain => |domain| domain == other.domain,
        };
    }

    /// An entry-relative weak write can project fields and array elements
    /// without reading an intervening reference or the active variant tag.
    pub fn isStructuralWriteProjection(self: StorageSelector) bool {
        return self == .projection and switch (self.projection) {
            .field, .static_index, .dynamic_index => true,
            .variant, .dereference => false,
        };
    }

    pub fn embedded(self: StorageSelector) bool {
        return self == .projection and self.projection != .dereference;
    }
};

/// Exact caller-relative route. Conversion to the legacy flat InputPath is
/// partial; unsupported routes retain their identity here without granting
/// authority or inventing a different representable path. Preserving a route
/// is not a typing judgment: an abstract region has no implied record layout.
pub const InputRoute = struct {
    input_index: u32,
    selectors: []const StorageSelector = &.{},

    pub fn fromInputPath(allocator: std.mem.Allocator, path: InputPath) !InputRoute {
        const selectors = try allocator.alloc(StorageSelector, path.projections.len + @intFromBool(path.storage_domain != null));
        for (path.projections, 0..) |projection, index| selectors[index] = .{ .projection = projection };
        if (path.storage_domain) |domain| selectors[path.projections.len] = .{ .domain = domain };
        return .{ .input_index = path.input_index, .selectors = selectors };
    }

    pub fn append(self: InputRoute, allocator: std.mem.Allocator, selector: StorageSelector) !InputRoute {
        const selectors = try allocator.alloc(StorageSelector, self.selectors.len + 1);
        @memcpy(selectors[0..self.selectors.len], self.selectors);
        selectors[self.selectors.len] = selector;
        return .{ .input_index = self.input_index, .selectors = selectors };
    }

    pub fn toInputPath(self: InputRoute, allocator: std.mem.Allocator) !?InputPath {
        var domain: ?u32 = null;
        for (self.selectors, 0..) |selector, index| if (selector == .domain) {
            if (index + 1 != self.selectors.len) return null;
            domain = selector.domain;
        };
        const count = self.selectors.len - @intFromBool(domain != null);
        const projections = try allocator.alloc(place.Projection, count);
        for (self.selectors[0..count], projections) |selector, *projection| projection.* = selector.projection;
        return .{ .input_index = self.input_index, .projections = projections, .storage_domain = domain };
    }

    pub fn eql(self: InputRoute, other: InputRoute) bool {
        if (self.input_index != other.input_index or self.selectors.len != other.selectors.len) return false;
        for (self.selectors, other.selectors) |left, right| if (!left.eql(right)) return false;
        return true;
    }
};

/// May-access effects are independent of lifetime requirements and final
/// post-values: writing the same value still requires write authority.
pub const AccessMode = enum { read, write };
pub const InputAccess = struct {
    target: InputPath,
    mode: AccessMode,
    /// Access within observed backing, not necessarily within the witness.
    backing: bool = false,
    /// A checked write of numeric contents inside the backing reservation.
    /// Generic backing access alone does not establish this guarantee.
    numeric_backing_write: bool = false,
    /// An unbounded dispatch whose descriptor still has its entry value.
    /// This requires proof of the selected operation's access effects.
    virtual_method: ?u32 = null,
    /// If supplied, select the descriptor from the retained execution
    /// result identified by target instead of from the input itself.
    /// This route can prove empty effects without taking result custody.
    execution_output_path: ?[]const place.Projection = null,

    pub fn sameVirtualSelection(self: InputAccess, other: InputAccess) bool {
        if (self.virtual_method != other.virtual_method or !self.target.eql(other.target)) return false;
        const left = self.execution_output_path orelse return other.execution_output_path == null;
        const right = other.execution_output_path orelse return false;
        if (left.len != right.len) return false;
        for (left, right) |a, b| if (!a.eql(b)) return false;
        return true;
    }
};
pub const GlobalAccess = struct {
    /// Indexed module binding identity in the retained graph. Summary caches
    /// are graph-local; this is not a native address or a validity root.
    binding: u32,
    mode: AccessMode,
};

pub const CapturedStorage = struct {
    path: InputPath,
    /// A final generation needs an ordered proof; stale also represents an
    /// intermediate capture whose final generation cannot be established.
    phase: enum { entry, post, stale } = .entry,
};

pub const InputDependency = struct {
    path: InputPath,
    transfers_ownership: bool = false,
    /// Copy validity only; the produced value may refer to different storage.
    validity_only: bool = false,
};

pub const InputDomain = struct { path: InputPath, domain_index: u32 };

pub const OutputFieldEffect = struct {
    index: u32,
    value: *const ValueEffect,
};
pub const OutputDomainEffect = struct {
    domain_index: u32,
    value: *const ValueEffect,
    /// Caller-relative selectors for storage read while locating this region.
    required_reads: ?*const ValueEffect = null,
};

/// Stable compiler-owned identity for a fresh runtime fact produced while
/// evaluating a summarized expression.
pub const FreshEffectSource = usize;

/// Symbolic value facts for a function output. All references to caller state
/// remain expressed as InputPath until call instantiation.
pub const FreshExecution = struct {
    source: FreshEffectSource,
    inputs: *const ValueEffect,
    input_type: u32,
    transfers_custody: bool = false,
    result: ExecutionResult = .unavailable,
};

/// A verified relation between the result and the submitted snapshot.
pub const ExecutionResult = union(enum) {
    unavailable,
    forwarded_input: u32,
    updated_input: *const ValueEffect,
};

/// A universal relation to an evaluated input observation. This is not a
/// lifetime dependency or an access grant. Containment never implies identity.
pub const ReferenceRelation = struct {
    source: InputPath,
    grade: Grade = .identity,

    /// checked_backing preserves membership of the complete output extent
    /// in the backing reservation, conditional on a bounded source. The
    /// output may extend beyond the source view. backing preserves origin only.
    pub const Grade = enum { identity, contained, checked_backing, backing };

    /// Common strength for alternatives and transitive reference derivations.
    pub fn weaker(a: Grade, b: Grade) Grade {
        if (a == .backing or b == .backing) return .backing;
        if (a == .checked_backing or b == .checked_backing) return .checked_backing;
        if (a == .contained or b == .contained) return .contained;
        return .identity;
    }

    pub fn implies(actual: Grade, required: Grade) bool {
        return weaker(actual, required) == required;
    }

    pub fn common(a: ?ReferenceRelation, b: ?ReferenceRelation) ?ReferenceRelation {
        const left = a orelse return null;
        const right = b orelse return null;
        if (!left.source.eql(right.source)) return null;
        return .{ .source = left.source, .grade = weaker(left.grade, right.grade) };
    }

    /// The intermediate observation must already be resolved by the caller.
    /// This operation neither follows reference contents nor proves liveness.
    pub fn then(self: ReferenceRelation, next: Grade) ReferenceRelation {
        return .{ .source = self.source, .grade = weaker(self.grade, next) };
    }

    pub fn eql(a: ReferenceRelation, b: ReferenceRelation) bool {
        return a.grade == b.grade and a.source.eql(b.source);
    }
};

/// Method indices are sorted by interface order. A join keeps only guarantees
/// established by both alternatives, even if their implementations differ.
pub fn commonVirtualNoAccess(allocator: std.mem.Allocator, left: []const u32, right: []const u32) ![]const u32 {
    if (std.mem.eql(u32, left, right)) return left;
    var common: std.ArrayList(u32) = .empty;
    var a: usize = 0;
    var b: usize = 0;
    while (a < left.len and b < right.len) {
        switch (std.math.order(left[a], right[b])) {
            .lt => a += 1,
            .gt => b += 1,
            .eq => {
                try common.append(allocator, left[a]);
                a += 1;
                b += 1;
            },
        }
    }
    return common.toOwnedSlice(allocator);
}

test "erased access guarantees meet by operation index" {
    const common = try commonVirtualNoAccess(std.testing.allocator, &.{ 0, 2 }, &.{ 1, 2, 3 });
    defer std.testing.allocator.free(common);
    try std.testing.expectEqualSlices(u32, &.{2}, common);
}

pub const TaskOutputSelection = struct {
    receipt: InputPath,
    // A projected selection can prove access effects. Only selection of the
    // whole result can reissue its ownership.
    projection: []const place.Projection = &.{},

    pub fn common(left: ?*const TaskOutputSelection, right: ?*const TaskOutputSelection) ?*const TaskOutputSelection {
        const a = left orelse return null;
        const b = right orelse return null;
        if (a == b) return a;
        if (!a.receipt.eql(b.receipt) or a.projection.len != b.projection.len) return null;
        for (a.projection, b.projection) |x, y| if (!x.eql(y)) return null;
        return a;
    }
};

pub const ValueEffect = struct {
    task_output: ?*const TaskOutputSelection = null,
    /// Facts describing the staged execution output. This
    /// selects access evidence only and conveys no ownership or lifetime.
    staged_output: ?*const ValueEffect = null,
    /// An authenticated observation of the sole fresh dependency.
    observes_fresh_backing: bool = false,
    /// Copies address bits from an exact input snapshot.
    input_backing_observation: ?InputPath = null,
    owns_fresh_backing: bool = false,
    /// Exact read-only observation of immutable module scalar storage.
    static_reference: ?u32 = null,
    /// A possible reference result has no retained target-selection recipe.
    /// Lifetime dependencies are retained independently of target precision.
    /// The erased receiver retains concurrent reference authority.
    concurrent_receiver: bool = false,
    virtual_receiver_input: ?InputPath = null,
    /// Every possible returned receiver must retain concurrent authority.
    concurrent_receiver_inputs: []const InputPath = &.{},
    /// Operation indices with verified empty memory effects.
    virtual_no_access: []const u32 = &.{},
    reference_target_incomplete: bool = false,
    /// Verified reference relation, never a may-dependency or authority.
    /// Missing evidence does not describe an empty access footprint.
    reference_relation: ?ReferenceRelation = null,
    /// Preserves the use-site check for declared dependencies across calls.
    explicit_dependency: bool = false,
    input_dependencies: []const InputDependency = &.{},
    /// Scalar/raw facts copied without borrowing the source lifetime.
    input_storage_capabilities: []const InputPath = &.{},
    storage_capability_incomplete: bool = false,
    /// Every selected source must carry permission before the returned value
    /// can prove acquisition authorization. This grants no permission itself.
    input_storage_authorizations: []const InputPath = &.{},
    /// Select acquisition identity without copying establishment permission.
    input_acquisition_origins: []const InputPath = &.{},
    input_execution_receipts: []const InputPath = &.{},
    input_places: []const InputPath = &.{},
    /// Storage generations borrowed by a value, without making those places
    /// the value's referenced storage.
    input_generation_dependencies: []const InputPath = &.{},
    /// Borrow all reachable generations before receiver layout is erased. This
    /// resolves caller storage identities and never retains local storage.
    input_captured_storages: []const CapturedStorage = &.{},
    /// A virtual Self dependency names the erased receiver's value, not the
    /// lexical storage holding its handle. It carries validity only.
    input_receiver_values: []const InputPath = &.{},
    input_place_values: []const InputPath = &.{},
    /// Roots owned by the value at an input reference's place, borrowed as dependencies.
    input_owned_roots: []const InputPath = &.{},
    input_domains: []const InputDomain = &.{},
    domain_values: []const OutputDomainEffect = &.{},
    opaque_generation_dependencies: []const InputPath = &.{},
    opaque_storage_dependencies: []const InputPath = &.{},
    fields: []const OutputFieldEffect = &.{},
    /// Explicit replacements over a moved input. Other fields retain the
    /// facts of the evaluated input snapshot.
    fields_are_updates: bool = false,
    variants: []const OutputVariantEffect = &.{},
    known_choice_variant: ?u32 = null,
    fresh_dependencies: []const FreshEffectSource = &.{},
    fresh_executions: []const FreshExecution = &.{},
    /// Nominal cleanup can be required without acquiring storage. This marker
    /// checks ownership permissions without inventing a lifetime root.
    fresh_cleanup_obligation: bool = false,
    fresh_owned_roots: []const FreshEffectSource = &.{},
    integer_address: bool = false,
    foreign_storage: bool = false,
    fresh_storage_capabilities: []const FreshEffectSource = &.{},
    fresh_acquisition_origins: []const FreshEffectSource = &.{},
    unavailable_fresh_storage: []const FreshStorageCapabilityState = &.{},
};

pub const OutputVariantEffect = struct {
    index: u32,
    value: *const ValueEffect,
};

/// Symbolic post-state of a Place reached through a function input.
pub const PlacePostState = struct {
    /// Whether this exit establishes a value independently of entry occupancy.
    /// An initialized post-state alone may simply preserve the incoming value.
    pub const Initialization = enum { preserved, possible, definite };

    target: InputPath,
    initialization: Initialization = .preserved,
    initializedness: value_state.Initializedness,
    possible_initialization: ?value_state.Initialization = null,
    value: ValueEffect = .{},
    /// Proven entry-relative destinations of the reference stored in this slot.
    /// Lifetime dependencies alone never establish these identities.
    reference_targets: ?[]const InputPath = null,
    /// This selected reference access observes the destination's post-value;
    /// unrelated copies continue observing their entry generation.
    reference_refresh: bool = false,
    ends_previous_roots: bool = false,
    refreshes_storage_generation: bool = false,
    requires_available_destination: bool = false,
    opaque_ownership: OpaqueOwnershipConsumption = .none,
    opaque_storage: ?InputPath = null,
    may_repopulate_opaque_storage: bool = false,

    pub fn initializationFacts(self: PlacePostState) value_state.Initialization {
        return self.possible_initialization orelse .fromLegacy(self.initializedness);
    }

    pub fn initializationAfter(self: PlacePostState, before: value_state.Initialization) value_state.Initialization {
        const written = self.initializationFacts();
        if (self.initializedness == .initialized and !self.requires_available_destination and self.initialization == .possible)
            return before.weakWrite(written);
        return written;
    }

    pub fn setInitializationFacts(self: *PlacePostState, possibilities: value_state.Initialization) void {
        self.initializedness = possibilities.toLegacy();
        self.possible_initialization = if (@as(u3, @bitCast(possibilities)) == @as(u3, @bitCast(value_state.Initialization.fromLegacy(self.initializedness))))
            null
        else
            possibilities;
    }
};

pub const OpaqueOwnershipConsumption = enum {
    none,
    definite,
    conditional,
    ambiguous,
};

/// Capability use counts saturate at two: one consumption is valid, while
/// two means some execution can consume an input capability repeatedly.
pub const StorageCapabilityUse = struct {
    target: InputPath,
    /// A checked precondition, distinct from consuming an optional permission.
    requires_authorization: bool = false,
    minimum: u2 = 1,
    maximum: u2 = 1,
};

pub const StorageCapabilityConflict = struct {
    first: InputPath,
    second: InputPath,
};

/// Ordered observations and captures must not alias an incompatible mutation.
/// Coordinates are caller-relative; distinct inputs do not prove disjointness.
pub const StorageObservationConflict = struct {
    incompatible: InputPath,
    kind: enum { lifetime, concurrent_access, capture_update, reference_value_lifetime } = .lifetime,
    observed: InputPath,
    /// Compare captured reachable storage, including initializer sources,
    /// rather than only the receiver's lexical envelope.
    captures_reachable: bool = false,
};

pub const FreshStorageCapabilityState = struct {
    source: FreshEffectSource,
    maybe_consumed: bool = false,
};

pub const ChoiceCondition = @import("choice_conditions.zig").ChoiceCondition;
pub const ChoiceConditions = @import("choice_conditions.zig").ChoiceConditions;

/// A complete approximation under an explicitly represented conjunction.
/// Effects are shared between guards and contain no graph binding identities.
pub const GuardedSafetyEffects = struct {
    conditions: ChoiceConditions,
    effects: *const SafetySummary,
};

pub const SafetySummary = struct {
    input_accesses: []const InputAccess = &.{},
    global_accesses: []const GlobalAccess = &.{},
    /// Unknown external/erased effects cannot be interpreted as no access.
    /// This remains conservative until access contracts bound those calls.
    unknown_access: bool = false,
    /// Unconditional fields retain the conservative approximation for unknown
    /// conditions. Guarded records cannot silently remove those obligations.
    guarded_effects: []const GuardedSafetyEffects = &.{},
    /// Inferred regions cover every returning path. Declaration guards alone
    /// are conditional promises and cannot establish exhaustive coverage.
    guarded_returns_complete: bool = false,
    /// A body-certified move of the entire evaluated input value.
    /// May-dependencies and partial ownership transfers cannot establish this.
    exact_moved_input: ?u32 = null,
    outputs: []const ValueEffect = &.{},
    storage_capability_uses: []const StorageCapabilityUse = &.{},
    storage_capability_conflicts: []const StorageCapabilityConflict = &.{},
    storage_observations: []const InputPath = &.{},
    storage_observation_conflicts: []const StorageObservationConflict = &.{},
    required_live_inputs: []const InputPath = &.{},
    required_transfers: []const InputPath = &.{},
    unresolved_transfer: bool = false,
    /// A native handoff may end the sender observations of these input owners.
    retired_input_owners: []const InputPath = &.{},
    /// Using stored elements requires their hidden external dependencies;
    /// merely accessing or freeing allocation metadata does not.
    required_opaque_inputs: []const InputPath = &.{},
    input_post_states: []const PlacePostState = &.{},
    /// Post-states retained separately for a choice-valued function result.
    /// Selectors identify the output field and its choice variant.
    outcome_post_states: []const OutcomePostStates = &.{},
    opaque_storage_effects: []const OpaqueStorageEffect = &.{},
    opaque_relocation_sources: []const InputPath = &.{},
    opaque_storage_empties: []const InputPath = &.{},
    completed_executions: []const InputPath = &.{},
    invalidated_domains: []const InputDomain = &.{},

    /// A borrowed view of the current outcome effects, retaining common
    /// provenance and obligations. No derived copy is stored or refreshed.
    pub fn outcomeEffects(self: SafetySummary, outcome: OutcomePostStates) SafetySummary {
        var selected = self;
        selected.guarded_effects = &.{};
        selected.outcome_post_states = &.{};
        selected.input_post_states = outcome.input_post_states;
        selected.invalidated_domains = outcome.invalidated_domains;
        selected.opaque_storage_empties = outcome.opaque_storage_empties;
        selected.completed_executions = outcome.completed_executions;
        return selected;
    }
};

pub const OutcomePostStates = struct {
    /// A selector with no returning exit has vacuous post-state guarantees.
    reachable: bool = true,
    /// Tags of the enclosing payload choices, from outermost to innermost.
    parent_variants: []const u32 = &.{},
    output_index: u32 = 0,
    variant_index: u32,
    input_post_states: []const PlacePostState,
    invalidated_domains: []const InputDomain = &.{},
    opaque_storage_empties: []const InputPath = &.{},
    completed_executions: []const InputPath = &.{},
};

pub const OpaqueStorageEffect = struct {
    storage: InputPath,
    hidden_dependencies: ValueEffect,
};

test "symbolic input routes flatten without losing selector identity" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const alphabet = [_]StorageSelector{
        .{ .projection = .{ .field = 0 } }, .{ .projection = .{ .field = 1 } },
        .{ .projection = .dereference },    .{ .domain = 0 },
        .{ .domain = 1 },
    };
    var count: usize = 1;
    for (0..4) |length| {
        for (0..count) |encoded| {
            var selectors: [3]StorageSelector = undefined;
            var digits = encoded;
            for (selectors[0..length]) |*selector| {
                selector.* = alphabet[digits % alphabet.len];
                digits /= alphabet.len;
            }
            const route = InputRoute{ .input_index = 7, .selectors = selectors[0..length] };
            if (try route.toInputPath(allocator)) |flat| {
                const roundtrip = try InputRoute.fromInputPath(allocator, flat);
                try std.testing.expect(route.eql(roundtrip));
            }
        }
        count *= alphabet.len;
    }
}
