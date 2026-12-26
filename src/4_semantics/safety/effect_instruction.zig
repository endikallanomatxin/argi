//! Transient elementary effects consumed by the symbolic effect builder.
const std = @import("std");

pub const Property = struct {
    region: u32,
    kind: Kind,

    const lexical_bit: u32 = 1 << 31;

    /// A frame-local storage identity. Only the graph that owns the frame may
    /// name it; published interprocedural boundaries use symbolic regions.
    pub fn lexicalRegion(ordinal: u31) u32 {
        return lexical_bit | @as(u32, ordinal);
    }

    pub fn isLexicalRegion(region: u32) bool {
        return region & lexical_bit != 0;
    }

    pub fn lexicalOrdinal(region: u32) u31 {
        std.debug.assert(isLexicalRegion(region));
        return @truncate(region);
    }

    pub const Kind = enum {
        occupancy,
        authority,
        read_authority,
        shared,
        backing_valid,
        observation,
        control,
        local_control,
        variant_tag,
        generation,
        generation_snapshot,
        acquisition_receipt,
        acquisition_origin,
        execution_receipt,
        // The same witness suspends grants for different durations.
        // A synchronous copy releases its source, never the worker's loans.
        pending_copy,
        pending_execution,
        reference_origin,
        custody,
        value_custody,
        value_occupied,
        value_generation,

        pub fn valueKind(self: Kind) Kind {
            return switch (self) {
                .custody => .value_custody,
                .occupancy => .value_occupied,
                else => self,
            };
        }

        pub fn isValueProperty(self: Kind) bool {
            return self == .value_custody or self == .value_generation or self == .value_occupied or self.isReceipt();
        }

        pub fn isReceipt(self: Kind) bool {
            return self == .acquisition_receipt or self == .execution_receipt;
        }

        /// A callee creates results in its own vacant frame. Installing
        /// them in the caller must preserve any outstanding obligation.
        pub fn requiresVacantResult(self: Kind) bool {
            return self.isReceipt() or self == .value_custody or self == .acquisition_origin;
        }

        pub fn isReceiptIdentity(self: Kind) bool {
            return self.isReceipt() or self == .acquisition_origin or self.isSuspension();
        }

        pub const suspensions = [_]Kind{ .pending_copy, .pending_execution };

        pub fn isSuspension(self: Kind) bool {
            return std.mem.indexOfScalar(Kind, &suspensions, self) != null;
        }

        pub fn isBoolean(self: Kind) bool {
            return !self.isGeneration() and !self.isReceiptIdentity() and !self.isCustody() and self != .reference_origin;
        }

        pub fn isControl(self: Kind) bool {
            return self == .control or self == .local_control or self == .variant_tag;
        }

        pub fn followsStorageAlias(self: Kind) bool {
            return switch (self) {
                .control,
                .local_control,
                .variant_tag,
                .generation_snapshot,
                .acquisition_receipt,
                .execution_receipt,
                .backing_valid,
                .reference_origin,
                .value_custody,
                .value_occupied,
                .value_generation,
                => false,
                else => true,
            };
        }

        /// Dropping an interface result with a linear obligation needs an
        /// explicit transfer or disposal, even for properties of local slots.
        pub fn requiresDisposition(self: Kind) bool {
            return self.isCustody() or self.isReceipt() or self.isSuspension();
        }

        pub fn isCustody(self: Kind) bool {
            return self == .custody or self == .value_custody;
        }

        pub fn isGeneration(self: Kind) bool {
            return self == .generation or self == .generation_snapshot or self == .value_generation;
        }

        fn canCompareIdentity(self: Kind, other: Kind) bool {
            return (self.isGeneration() and other.isGeneration()) or
                (self == .reference_origin and other == .reference_origin) or
                ((self == .execution_receipt or self.isSuspension()) and
                    (other == .execution_receipt or other.isSuspension())) or
                (self == .acquisition_receipt and other == .acquisition_receipt) or
                (self == .acquisition_origin and other == .acquisition_origin);
        }

        pub fn canCopyFrom(self: Kind, source: Kind) bool {
            if (self == .variant_tag or source == .variant_tag) return self == source;
            if (self.isControl() or source.isControl()) return self == .local_control and source.isControl();
            return self == source or (self.isCustody() and source.isCustody()) or (self.isBoolean() and source.isBoolean()) or
                (self.isGeneration() and source.isGeneration());
        }
    };
};
/// The origin and the observed version are independent graph operands.
/// A missing bundle names the storage directly. Only a current generation
/// captures a new observation, all other sources preserve their snapshots.
pub const ObservationSource = struct {
    region: u32,
    observation: Property,
    bundle_region: ?u32 = null,
    /// Only for a new selection. Copies inherit both identity and version.
    projection: ?Property = null,

    pub fn originProperty(self: ObservationSource) ?Property {
        return .{ .region = self.bundle_region orelse return null, .kind = .reference_origin };
    }

    /// A generation port names a fixed place by its coordinate. A stored
    /// origin port selects a place by its reaching value. Neither supplies
    /// the saved version, occupancy or grant required to use that place.
    pub fn selection(self: ObservationSource) Property {
        return self.originProperty() orelse .{ .region = self.region, .kind = .generation };
    }

    pub fn current(region: u32) ObservationSource {
        return .{ .region = region, .observation = .{ .region = region, .kind = .generation } };
    }

    pub fn stored(region: u32) ObservationSource {
        return .{ .region = region, .bundle_region = region, .observation = .{ .region = region, .kind = .generation_snapshot } };
    }
};

pub const DiagnosticId = enum(u32) { _ };

pub const Action = union(enum) {
    set: bool,
    require: bool,
    /// Demand a property of a logical capability without accessing its bytes.
    authorize,
    copy,
    fresh,
    acquire_custody,
    clear_observation,
    name_lexical_storage,
    clear_receipt,
    require_available: bool,
    consume_receipt,
    // Authentication is supplied by the operation issuing the event.
    // The carrier itself is moved or consumed independently.
    release_loan: enum { copied, completed },
    destroy_custody,
    move_linear,
    issue_receipt_if,
    clear_custody,
    require_identity: bool,
    require_location,
};

/// A condition supplied by the execution unit. Its identity belongs to
/// the Semantic Graph and survives parameter binding unchanged.
pub const EntryRequirement = union(enum) {
    module_access: Property,
    erased_dispatch: @import("../global/graph.zig").GlobalVirtualCallId,
};

pub const Instruction = struct {
    pub const Cursor = struct {
        remaining: []const Instruction,

        pub fn next(self: *Cursor, _: std.mem.Allocator) error{}!?Instruction {
            if (self.remaining.len == 0) return null;
            defer self.remaining = self.remaining[1..];
            return self.remaining[0];
        }
    };

    pub const PropertyOperation = struct {
        action: Action,
        target: Property,
        source: ?Property = null,
        other: ?Property = null,

        pub fn operand(self: PropertyOperation) Property {
            return self.source orelse self.target;
        }

        pub fn validate(self: PropertyOperation) error{InvalidProperty}!void {
            const target = self.target.kind;
            const source = self.operand().kind;
            if ((self.action == .require_identity or self.action == .require_location) != (self.other != null))
                return error.InvalidProperty;
            switch (self.action) {
                .require_location => if (target != .reference_origin or self.source != null or
                    (self.other.?.kind != .generation and self.other.?.kind != .value_generation)) return error.InvalidProperty,
                .require_identity => if (!target.canCompareIdentity(source) or !source.canCompareIdentity(self.other.?.kind))
                    return error.InvalidProperty,
                .fresh => if (target != source or (target != .generation and target != .value_generation and !target.isReceipt())) return error.InvalidProperty,
                .copy => if (target.isSuspension()) {
                    if (source != .execution_receipt) return error.InvalidProperty;
                } else if (target.requiresDisposition() or !target.canCopyFrom(source)) return error.InvalidProperty,
                .clear_observation => if (source != target or
                    (target != .reference_origin and target != .generation_snapshot and target != .backing_valid)) return error.InvalidProperty,
                .name_lexical_storage => if (source != target or target != .reference_origin or !Property.isLexicalRegion(self.target.region)) return error.InvalidProperty,
                .issue_receipt_if => if (target != .acquisition_receipt or source != .control) return error.InvalidProperty,
                .move_linear => if (target.isSuspension() or !target.requiresDisposition() or !target.canCopyFrom(source)) return error.InvalidProperty,
                .clear_receipt => if (source != target or !target.isReceiptIdentity()) return error.InvalidProperty,
                .require_available => if (source != target or !target.requiresDisposition()) return error.InvalidProperty,
                .destroy_custody => if (target != .custody or self.source != null) return error.InvalidProperty,
                .release_loan => if (target != .execution_receipt or self.source != null) return error.InvalidProperty,
                .consume_receipt => if (source != target or !target.isReceipt()) return error.InvalidProperty,
                .acquire_custody, .clear_custody => if (!target.isCustody() or source != target) return error.InvalidProperty,
                .set => if (target == .control or source == .control or !target.isBoolean() or !source.isBoolean()) return error.InvalidProperty,
                .authorize => if (self.source != null or (target != .occupancy and target != .authority and target != .read_authority)) return error.InvalidProperty,
                .require => if (!target.isBoolean() or !source.isBoolean()) return error.InvalidProperty,
            }
        }
    };

    /// One receipt can cover several places. Issue it once before lending,
    /// consume it once after all restores at certified completion. The
    /// caller validates the selected observations before handing them off.
    /// A read loan suspends only writes. Both modes require a full grant
    /// on entry and check its exact suspended state before restoration.
    pub const LoanMode = enum { read, exclusive };

    pub fn executionLoan(mode: LoanMode, pending: Property, receipt: Property, phase: enum { lend, enter_worker, restore }, diagnostic: DiagnosticId) ![7]Instruction {
        if (receipt.kind != .execution_receipt or !pending.kind.isSuspension()) return error.InvalidProperty;
        const region = pending.region;
        const read: Property = .{ .region = region, .kind = .read_authority };
        const write: Property = .{ .region = region, .kind = .authority };
        if (phase == .enter_worker and pending.kind == .pending_copy) return error.InvalidProperty;
        const restore = phase != .lend;
        return .{
            .{ .operation = .{ .property = .{ .target = receipt, .action = .{ .require_available = true } } }, .diagnostic = diagnostic },
            .{ .operation = .{ .property = if (restore)
                .{ .target = pending, .other = receipt, .action = .{ .require_identity = true } }
            else
                .{ .target = pending, .action = .{ .require_available = false } } }, .diagnostic = diagnostic },
            .{ .operation = .{ .property = .{ .target = read, .action = .{ .require = mode == .read or !restore } } }, .diagnostic = diagnostic },
            .{ .operation = .{ .property = .{ .target = write, .action = .{ .require = !restore } } }, .diagnostic = diagnostic },
            .{ .operation = .{ .property = if (restore)
                .{ .target = pending, .action = .clear_receipt }
            else
                .{ .target = pending, .source = receipt, .action = .copy } } },
            .{ .operation = .{ .property = .{ .target = read, .action = .{ .set = mode == .read or restore } } } },
            .{ .operation = .{ .property = .{ .target = write, .action = .{ .set = restore and (phase != .enter_worker or mode == .exclusive) } } } },
        };
    }

    /// One possible outcome of an acquisition. The outcome remains
    /// observable after the receipt is consumed. Failure issues no token.
    pub fn acquisition(outcome: Property, receipt: Property, diagnostic: DiagnosticId, success: bool) ![2]Instruction {
        if (outcome.kind != .local_control or receipt.kind != .acquisition_receipt)
            return error.InvalidProperty;
        return [_]Instruction{
            .{ .operation = .{ .property = .{
                .target = receipt,
                .action = if (success) .fresh else .{ .require_available = false },
            } }, .diagnostic = diagnostic },
            .{ .operation = .{ .property = .{ .target = outcome, .action = .{ .set = success } } } },
        };
    }

    pub const ObservationAccess = struct {
        origin: Property,
        /// Validate the selected backing's parent as well. Formal inputs
        /// in this set carry the parent obligation to their callers.
        checked_inputs: ?[]const u32 = null,
        use: union(enum) {
            /// Establishes only temporal validity. Forming a dependency
            /// does not read the referent or initialize its storage.
            observe: Validation,
            /// Query a linear obligation without acquiring or consuming it.
            available: struct { kind: Property.Kind, expected: bool, diagnostic: DiagnosticId },
            /// Follow the version committed by this writer. After cleanup
            /// the position remains vacant. An optional prepared value
            /// occupies it and gives the position another generation.
            commit: ?struct { source: Property, occupied: DiagnosticId, empty_source: DiagnosticId },
            read: struct {
                validation: Validation,
                authority: DiagnosticId,
                occupancy: ?DiagnosticId,
                write_authority: ?DiagnosticId = null,
                /// Both transitions require write authority without
                /// demanding an initialized payload.
                consume: union(enum) { none, slot: DiagnosticId, storage: DiagnosticId } = .none,
            },
            write: struct {
                validation: Validation,
                operands: []const Instruction,
                authority: DiagnosticId,
                /// A projection preserves the containing value. Initialization
                /// consumes vacancy. A whole plain store permits either state.
                mode: union(enum) { whole, projected: DiagnosticId, initialize: DiagnosticId },
                read_authority: ?DiagnosticId = null,
            },
        },

        pub const Validation = struct {
            generation: Property,
            backing: DiagnosticId,
            temporal: DiagnosticId,
        };
    };

    operation: union(enum) {
        property: PropertyOperation,
        require_entry: EntryRequirement,
        stop,
        open_lexical_storage: struct { region: u32, writable: bool },
        establish_storage: struct {
            receipt: Property,
            region: u32,
            vacant: DiagnosticId,
        },
        /// Transfer all observation components without moving custody.
        observe: struct { source: ObservationSource, destination: u32, mode: enum { copy, share, move, restrict, borrow, lifetime } = .copy },
        /// Constrain a derived observation by a second, independent lifetime.
        /// Both operands are snapshots, never permissions to access a parent.
        derive_storage: struct { target: u32, backing: u32 },
        /// End temporal access. A frame can close its own lexical storage;
        /// explicit termination requires authority over the region.
        /// Values and custody remain until explicitly disposed.
        end_storage_lifetime: struct {
            region: u32,
            cause: enum { authority, scope } = .authority,
        },
        /// Commit a release after its implementation and access obligations
        /// have been checked. The selected storage must still have custody.
        retire_storage: u32,
        /// Resolve the selected region against the reaching graph before
        /// validating its parent and optionally committing retirement.
        access_observation: ObservationAccess,
        /// A projected value follows its container's identity. The value
        /// itself may name completely unrelated storage.
        reflect_projection: struct {
            containers: [2]Property,
            source: Property,
            target: Property,
        },
        require_separation: struct {
            operands: [2]Property,
            relation: @import("place.zig").StorageRelation,
        },
    },
    /// Consecutive structural copies take their sources from one pre-state.
    parallel_copy: bool = false,
    diagnostic: ?DiagnosticId = null,
};
