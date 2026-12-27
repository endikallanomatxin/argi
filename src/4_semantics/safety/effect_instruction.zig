//! Transient elementary effects consumed by the symbolic effect builder.
const std = @import("std");
const Member = @import("value_ports.zig").Member;

pub const Property = struct {
    region: u32,
    kind: Kind,

    const lexical_bit: u32 = 1 << 31;
    const field_bit: u32 = 1 << 30;

    /// A projected owner has its own place. Only a projection through
    /// borrowed storage can coincide with another symbolic formal. A
    /// by-value copy and its fields live in the receiving frame.
    pub fn fieldRegion(ordinal: u29, borrowed: bool) u32 {
        return field_bit | (@as(u32, ordinal) << 1) | @intFromBool(!borrowed);
    }

    fn isField(region: u32) bool {
        return region & (lexical_bit | field_bit) == field_bit;
    }

    pub fn isFramePlace(region: u32) bool {
        return isLexicalRegion(region) or (isField(region) and region & 1 != 0);
    }

    /// The spelling of a port describes its layout, not a second store.
    /// Saved generations and by-value tokens have no alias frontier.
    pub fn storageKind(self: Property) ?Kind {
        if (isField(self.region)) switch (self.kind) {
            .value_generation => return .generation,
            .value_custody => return .custody,
            else => {},
        };
        return if (self.kind.followsStorageAlias()) self.kind else null;
    }

    pub fn sharesFrontier(self: Property, other: Property) bool {
        const kind = self.storageKind() orelse return false;
        return other.storageKind() == kind;
    }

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
            return self.isReceipt() or self == .acquisition_origin;
        }

        pub fn isGrant(self: Kind) bool {
            return self == .read_authority or self == .authority;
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
            return self.isCustody() or self.isReceipt();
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
                (self == .execution_receipt and other == .execution_receipt) or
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
    /// Load the observation held at this path in the selected container.
    /// Traversal checks belong to the load. A copy retains only its value.
    through: ?*const Member = null,
    /// Only for a new selection. Copies inherit both identity and version.
    /// From the outermost owned field to the innermost. A plain
    /// descendant needs their lifetimes but owns none of their tokens.
    projection: ?struct { member: ?*const Member, exact: bool = true } = null,

    fn selectsContents(self: ObservationSource) bool {
        return self.through != null or (self.originProperty() != null and self.projection != null and self.projection.?.member != null);
    }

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

/// One execution can suspend several grants. The packet's bytes are
/// released after copying, its captures only on refusal or completion.
pub const LoanEnd = enum { copied, completed };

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
    release_loan: LoanEnd,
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
                .copy => if (target.requiresDisposition() or !target.canCopyFrom(source)) return error.InvalidProperty,
                .clear_observation => if (source != target or
                    (target != .reference_origin and target != .generation_snapshot and target != .backing_valid)) return error.InvalidProperty,
                .name_lexical_storage => if (source != target or target != .reference_origin or !Property.isLexicalRegion(self.target.region)) return error.InvalidProperty,
                .issue_receipt_if => if (target != .acquisition_receipt or source != .control) return error.InvalidProperty,
                .move_linear => if (!target.requiresDisposition() or !target.canCopyFrom(source)) return error.InvalidProperty,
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

    /// Lend and worker admission check the same selected storage. An
    /// ordinary completion needs only the receipt. A named restoration
    /// additionally checks that it is returning this particular loan.
    pub const LoanMode = enum { read, exclusive };
    pub const Grant = struct {
        region: u32,
        mode: LoanMode,
        until: LoanEnd,

        /// The copy source must be reusable at a different deadline.
        pub fn sharedCapture(self: Grant) bool {
            return self.mode == .read and self.until == .completed;
        }
    };
    pub const Loan = struct {
        receipt: Property,
        phase: enum { lend, enter_worker, require },
        targets: union(enum) { one: Grant, many: []const Grant },
        separation: ?DiagnosticId = null,

        pub fn grants(self: *const Loan) []const Grant {
            return switch (self.targets) {
                .one => |*target| @as(*const [1]Grant, target),
                .many => |targets| targets,
            };
        }

        pub fn instruction(self: Loan, diagnostic: DiagnosticId) !Instruction {
            if (self.receipt.kind != .execution_receipt) return error.InvalidProperty;
            for (self.grants()) |target| {
                if (target.until == .copied and (self.phase == .enter_worker or target.mode != .read))
                    return error.InvalidProperty;
            }
            return .{ .operation = .{ .loan = self }, .diagnostic = diagnostic };
        }
    };

    pub fn executionLoan(mode: LoanMode, region: u32, receipt: Property, until: LoanEnd, phase: @FieldType(Loan, "phase"), diagnostic: DiagnosticId) !Instruction {
        return Loan.instruction(.{
            .targets = .{ .one = .{ .region = region, .mode = mode, .until = until } },
            .receipt = receipt,
            .phase = phase,
        }, diagnostic);
    }

    /// One receipt can suspend several grants. Check every named
    /// participant before returning all matching grants in one step.
    pub fn releaseLoan(receipt: Property, until: LoanEnd) Instruction {
        return .{ .operation = .{ .property = .{ .target = receipt, .action = .{ .release_loan = until } } } };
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
        source: ObservationSource,
        /// Require an acquired target. Formal inputs in this set carry
        /// the provenance obligation to their callers. Lifetime bounds
        /// belong to the observation and are checked on every use.
        checked_inputs: ?[]const u32 = null,
        /// Match the checked observation against a private binding. A
        /// selected endpoint binds the backing and its lifetime anchor
        /// separately. It never saves the right to spend a selection.
        witness: ?*const Witness = null,
        use: union(enum) {
            /// Establishes only temporal validity. Forming a dependency
            /// does not read the referent or initialize its storage.
            observe: Validation,
            /// Query a linear obligation without acquiring or consuming it.
            available: struct {
                kind: Property.Kind,
                expected: bool,
                diagnostic: DiagnosticId,
                member: ?*const Member = null,
            },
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

        pub const Witness = struct {
            target: u32,
            bound: ?u32 = null,
            bind_vacant: bool,
            diagnostic: DiagnosticId,
        };

        pub const Validation = struct {
            backing: DiagnosticId,
            temporal: DiagnosticId,
        };
    };

    operation: union(enum) {
        property: PropertyOperation,
        loan: Loan,
        require_entry: EntryRequirement,
        stop,
        open_lexical_storage: struct { region: u32, writable: bool },
        establish_storage: struct {
            receipt: Property,
            region: u32,
            vacant: DiagnosticId,
        },
        /// Read both inputs before installing the result. A bound adds
        /// a lifetime without contributing its identity or authority.
        observe: struct {
            source: ObservationSource,
            destination: u32,
            mode: union(enum) {
                copy,
                share,
                move,
                lifetime,
                restrict: ObservationSource,
                borrow: struct { bound: ObservationSource, writable: bool = false },
                select_slot: ObservationSource,
            } = .copy,
        },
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

    /// Checks, fresh views and control cannot retire a place or
    /// consume a grant. A prepared RHS is narrower still, since it
    /// cannot overwrite an evaluated observation either.
    pub fn preserves(instructions: []const Instruction, frame: enum { storage, operands }) bool {
        for (instructions) |op| switch (op.operation) {
            .property => |property| switch (property.action) {
                .require, .authorize, .require_identity, .require_location, .require_available => {},
                // Vacating an addressless value never invalidates its referents.
                .set, .copy => if (!property.target.kind.isControl() and
                    !(frame == .storage and property.target.kind == .value_occupied)) return false,
                else => return false,
            },
            .require_entry, .stop => {},
            .observe => |transfer| if (frame == .operands or transfer.mode == .move) return false,
            .access_observation => |access| {
                if (access.witness != null) return false;
                switch (access.use) {
                    .observe, .available => {},
                    .read => |read| if (read.consume != .none) return false,
                    .write, .commit => return false,
                }
            },
            else => return false,
        };
        return true;
    }

    /// Snapshot copying alone is independent of the caller. A new
    /// projection of a saved pointer needs its reaching memory version.
    pub fn needsStorage(self: Instruction) bool {
        return switch (self.operation) {
            .access_observation => true,
            .observe => |transfer| transfer.source.selectsContents() or switch (transfer.mode) {
                .restrict, .select_slot => |bound| bound.selectsContents(),
                .borrow => |loan| loan.bound.selectsContents(),
                else => false,
            },
            else => false,
        };
    }
};
