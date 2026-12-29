-- Scheduling is independent of I/O capabilities. The erased ABI transports
-- audited inputs and results; typed packaging remains in async/await.
_TaskEntry(.invocation: _ExecutionInvocation) -> (): CFunctionPointer(.isolated = true)

_TaskLayout := (
    ._input_size: UIntNative, ._output_size: UIntNative,
    ._input_alignment: UIntNative, ._output_alignment: UIntNative
)

-- A provider can forward the whole offer or submit it exactly once.
TaskRequest: Type = _ExecutionOffer

-- This role exposes the capture used to synchronize an accepted offer.
-- Dispatch uses the provider, never this safety specification.
_SubmissionRole := (.authorization: $&ForeignFunctionInterface)
_submission_effects := (
    .self: $&_SubmissionRole, .request: TaskRequest
) -> (.result: Errable#(TaskReceipt, (..task_start_failed))) {
    result = _start_task(.request = ~request, .ffi = self&.authorization, .inline_run = 0)
}

Executor#(.Provider: Type): Contract = (
    .state: Region#(Provider)
    .submit: (
        .self: $&Provider, .request: TaskRequest
    ) -> (.result: Errable#(TaskReceipt, (..task_start_failed))) where {
        effects_like(_submission_effects)
        writes(self.state)
        reads(request._input)
        on result ..ok { owns(result) depends_on(result, self) carries_execution(result, request) }
        on result ..error { completes_execution(request) }
    }
)

-- Audited native footprints describe synchronous access to Argi storage. The
-- initial copy reads the source buffer; join and destroy touch only private
-- runtime storage. Worker access remains governed by the execution receipt.
_task_start(.slot: UIntNative, .inline_run: CInt,
    .entry: _TaskEntry, .input: &Any, .input_size: UIntNative,
    .output_size: UIntNative, .input_alignment: UIntNative, .output_alignment: UIntNative
) -> (.handle: UIntNative): CFunction(.symbol = "_argi_task_start_buffers") where { reads(input) }

_task_join(.handle: UIntNative, .size: UIntNative) -> (.address: UIntNative): CFunction(
    .symbol = "_argi_task_join_result"
) where { no_access() }
_task_release_storage(.handle: UIntNative) -> (.status: CInt): CFunction(
    .symbol = "_argi_task_release_storage"
) where { no_access() }

ThreadedExecutor := (._ffi: $&ForeignFunctionInterface)
ThreadedExecutorInitArgs: Type = (.ffi: $&ForeignFunctionInterface)
implement Init#(ThreadedExecutor, ThreadedExecutorInitArgs) (
    .Result: Type = ThreadedExecutor
    .init = ThreadedExecutorInitArgs -> (.result: ThreadedExecutor) {
        result = (._ffi = ffi)
    }
)

-- The receipt cannot be fabricated outside bundled core. Its private handle
-- and FFI dependency are established only after the native adapter owns a task.
TaskReceipt := (
    ._ffi: $&ForeignFunctionInterface,
    ._entry: _TaskEntry, ._output_slot: UIntNative, ._access: _ExecutionReceipt,
    ._result_taken: Bool = false
)
implement Deinit#(TaskReceipt) (
    .deinit = (.self: $&TaskReceipt) -> () {
        _close_task(self)
    }
)

_close_task := (.self: $&TaskReceipt) -> () {
    _execution_complete(.receipt = $&self&._access, .ffi = self&._ffi, .release = true)
}

implement Executor#(ThreadedExecutor) (
    .authorization = capture(self._ffi)
    .state = region(self),
    .submit = (
        .self: $&ThreadedExecutor, .request: TaskRequest
    ) -> (.result: Errable#(TaskReceipt, (..task_start_failed))) {
        result = _start_task(.request = ~request, .ffi = self&._ffi, .inline_run = 0)
    }
)

-- Independent synchronous execution: no ThreadedExecutor and no OS worker.
-- The same stable-buffer and reclaim protocol owns its result until extraction.
InlineExecutor := (._ffi: $&ForeignFunctionInterface)
InlineExecutorInitArgs: Type = (.ffi: $&ForeignFunctionInterface)
implement Init#(InlineExecutor, InlineExecutorInitArgs) (
    .Result: Type = InlineExecutor
    .init = InlineExecutorInitArgs -> (.result: InlineExecutor) {
        result = (._ffi = ffi)
    }
)

-- Safe once-only execution boundary for application-defined executors. The
-- request stays opaque; callers cannot replace its entry or buffer layout.
execute_inline := (.request: TaskRequest, .ffi: $&ForeignFunctionInterface) -> (
    .result: Errable#(TaskReceipt, (..task_start_failed))
) {
    result = _start_task(.request = ~request, .ffi = ffi, .inline_run = 1)
}

_start_task := (.request: TaskRequest, .ffi: $&ForeignFunctionInterface, .inline_run: CInt) -> (
    .result: Errable#(TaskReceipt, (..task_start_failed))
) {
    entry ::= request._entry
    slot ::= request._output_slot
    access ::= _execution_start(.offer = ~request, .ffi = ffi, .inline_run = inline_run)
    if access._handle == 0 {
        _execution_complete(.receipt = $&access, .ffi = ffi, .release = true)
        result = ..error(.reason = ..task_start_failed)
        return
    }
    result = ..ok(._ffi = ffi, ._entry = entry, ._output_slot = slot, ._access = ~access)
}

implement Executor#(InlineExecutor) (
    .authorization = capture(self._ffi)
    .state = region(self),
    .submit = (
        .self: $&InlineExecutor, .request: TaskRequest
    ) -> (.result: Errable#(TaskReceipt, (..task_start_failed))) {
        result = execute_inline(.request = ~request, .ffi = self&._ffi)
    }
)

_TaskResultBlock: CStruct = (._bytes: [32]UInt8, ._count: UIntNative)
_task_result_block(.handle: UIntNative, .offset: UIntNative) -> (.block: _TaskResultBlock): CFunction(
    .symbol = "_argi_task_result_block"
) where { no_access() }
