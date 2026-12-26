-- Private receipts retain execution access until the task has joined.
_ExecutionReceipt := (._handle: UIntNative)

-- This audited operation performs the join, rather than accepting a caller's
-- assertion that work finished. Its handle is installed only by acceptance.
_execution_reclaim_native(.handle: UIntNative) -> (.status: CInt): CFunction(
    .symbol = "_argi_execution_reclaim"
) where { no_access() }

implement Deinit#(_ExecutionReceipt) (
    .deinit = (.self: $&_ExecutionReceipt) -> () {
        -- The enclosing owner must close the native task before disposal.
        if self&._handle != 0 { abort }
    }
)

-- The offer is the linear carrier before acceptance. Its private fields
-- describe the same invocation whose loans were checked before erasure.
_ExecutionOffer := (
    ._entry: _TaskEntry, ._input: &Any,
    ._layout: _TaskLayout,
    ._output_slot: UIntNative = 0, ._ready: Bool = false
)

implement Deinit#(_ExecutionOffer) (
    .deinit = (.self: $&_ExecutionOffer) -> () {
        _execution_refuse(.offer = self)
    }
)

_execution_lend := #(.t: Type, .output: Type) (.inputs: $&t, .entry: _TaskEntry) -> (.offer: _ExecutionOffer) {
    offer = (
        ._entry = entry, ._input = erase_mutable_reference#(t)(.base = inputs),
        ._layout = _task_layout#(t, output)(), ._ready = true
    )
}

_execution_transfer := #(.t: Type, .F: Function) (.inputs: &t, .entry: _TaskEntry, .slot: UIntNative) -> (.offer: _ExecutionOffer) {
    offer = (
        ._entry = entry, ._input = erase_reference#(t)(.base = inputs),
        ._layout = _task_layout#(t, result_of#(F))(), ._output_slot = slot, ._ready = true
    )
}

-- A discarded offer cannot have started work. Acceptance consumes the
-- entire offer and replaces it with a different kind of linear owner.
_execution_refuse := (.offer: $&_ExecutionOffer) -> () {
    offer&._ready = false
}

-- The adapter has finished reading the packet when it returns, even
-- on failure. A zero handle owns no work and can be closed immediately.
_execution_start := (.offer: _ExecutionOffer, .ffi: $&ForeignFunctionInterface, .inline_run: CInt) -> (.receipt: _ExecutionReceipt) {
    pending ::= ~offer
    -- Validate the provisional receipt before even an inline worker can run.
    if pending._ready == false { abort }
    handle ::= _task_start(
        .slot = pending._output_slot, .inline_run = inline_run,
        .ffi = ffi, .entry = pending._entry, .input = pending._input,
        .input_size = pending._layout._input_size, .output_size = pending._layout._output_size,
        .input_alignment = pending._layout._input_alignment,
        .output_alignment = pending._layout._output_alignment
    )
    receipt = (._handle = handle)
}

-- Both native operations wait for the worker. Only release destroys
-- the buffers. The adapter already remembers a successful join.
_execution_complete := (.receipt: $&_ExecutionReceipt, .ffi: $&ForeignFunctionInterface, .release: Bool = false) -> () {
    if release {
        if receipt&._handle == 0 { return }
        if _task_release_storage(.handle = receipt&._handle, .ffi = ffi) != 0 { abort }
        receipt&._handle = 0
    } else {
        if _execution_reclaim_native(.handle = receipt&._handle, .ffi = ffi) != 0 { abort }
    }
}

-- A private callback argument, minted by the adapter from its acquired buffers.
-- It is not an application-constructible certificate for an arbitrary address.
_ExecutionInvocation: CStruct = (
    ._identity: UIntNative, ._input: UIntNative, ._output: UIntNative,
    ._input_size: UIntNative, ._output_size: UIntNative,
    ._input_alignment: UIntNative, ._output_alignment: UIntNative
)

_execution_input := #(.t: Type) (.invocation: _ExecutionInvocation, .anchor: &Any) -> (.reference: $&t) {
    if invocation._identity == 0 or invocation._input == 0 or
        invocation._input_size != size_of(.type = t) or
        invocation._input_alignment != alignment_of(.type = t) or
        invocation._input % alignment_of(.type = t) != 0 { abort }
    reference = trusted_establish_inherited_reference#(t)(
        .raw = raw_pointer#(t)(.address = invocation._input), .root = anchor
    )
}

-- Consumes the worker result into the empty output of this invocation. The
-- temporary reference stays inside this operation. Publication occurs when
-- the worker returns and the consumer successfully joins.
_initialize_task_output := #(.t: Type) (.invocation: _ExecutionInvocation, .value: t) -> () {
    if invocation._identity == 0 or invocation._output == 0 or
        invocation._output_size != size_of(.type = t) or
        invocation._output_alignment != alignment_of(.type = t) or
        invocation._output % alignment_of(.type = t) != 0 { abort }
    anchor: UInt8 = 0
    root ::= erase_reference#(UInt8)(.base = &anchor)
    destination ::= trusted_establish_inherited_reference#(t)(
        .raw = raw_pointer#(t)(.address = invocation._output), .root = root
    )
    trusted_opaque_move#(.t: t)(.destination = destination, .source = ~value)
}

-- A linear witness for an exclusive loan of initialized plain storage.
-- The private field carries no identity. Only the safety effect issues it.
ExecutionWitness := (._reserved: Void)
implement Deinit#(ExecutionWitness) (
    .deinit = (.self: $&ExecutionWitness) -> () {}
)

execution_begin := #(.t: Type) (.storage: $&t) -> (.witness: ExecutionWitness) {
    witness = (._reserved = Void())
}

-- The caller has synchronized with the borrower, or proved that the
-- operation was never started. No access may escape this boundary.
trusted_execution_complete := #(.t: Type) (.storage: $&t, .witness: ExecutionWitness) -> () {}
