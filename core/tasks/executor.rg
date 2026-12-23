-- Scheduling is independent of I/O capabilities. The erased ABI transports
-- audited inputs and results; typed packaging remains in async/await.
_TaskEntry(.invocation: _ExecutionInvocation) -> (): CFunctionPointer(.isolated = true)

_TaskLayout := (
    ._input_size: UIntNative, ._output_size: UIntNative,
    ._input_alignment: UIntNative, ._output_alignment: UIntNative
)

-- Entry, layout and source are one authenticated request. Providers can forward
-- it, but cannot change an entry's buffer bounds or retain the source borrow.
TaskRequest := (
    ._entry: _TaskEntry, ._input: &Any,
    ._layout: _TaskLayout,
    ._output_slot: UIntNative = 0, ._access: _ExecutionReceipt
)

-- A request that was never accepted has no native execution to join. On
-- success its receipt moves into the returned task before request cleanup.
implement Deinit#(TaskRequest) (
    .deinit = (.self: $&TaskRequest) -> () {
        deinit(.self = $&self&._access)
    }
)

Executor#(.Provider: Type): Contract = (
    .state: Region#(Provider)
    .submit: (
        .self: $&Provider, .request: TaskRequest
    ) -> (.result: Errable#(TaskReceipt, (..task_start_failed))) where {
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
    assume ffi := self&._ffi
    _execution_complete(.receipt = $&self&._access,
        .join = ..some(.value = self&._ffi))
    if self&._access._handle == 0 { return }
    if _task_release_storage(.handle = self&._access._handle) != 0 { abort }
    self&._access._handle = 0
}

implement Executor#(ThreadedExecutor) (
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
    pending ::= ~request
    -- Validate the provisional receipt before even an inline worker can run.
    if pending._access._marker != 1 or pending._access._handle != 0 { abort }
    handle ::= _task_start(
        .slot = pending._output_slot, .inline_run = inline_run,
        .ffi = ffi, .entry = pending._entry, .input = pending._input,
        .input_size = pending._layout._input_size, .output_size = pending._layout._output_size,
        .input_alignment = pending._layout._input_alignment,
        .output_alignment = pending._layout._output_alignment
    )
    if handle == 0 {
        result = ..error(.reason = ..task_start_failed)
        return
    }
    pending._access._handle = handle
    pending._access._marker = 2
    result = ..ok(
        ._ffi = ffi, ._entry = pending._entry, ._output_slot = pending._output_slot,
        ._access = ~pending._access
    )
}

implement Executor#(InlineExecutor) (
    .state = region(self),
    .submit = (
        .self: $&InlineExecutor, .request: TaskRequest
    ) -> (.result: Errable#(TaskReceipt, (..task_start_failed))) {
        result = execute_inline(.request = ~request, .ffi = self&._ffi)
    }
)

_task_result_address := (.task: $&TaskReceipt, .size: UIntNative) -> (.address: UIntNative) {
    assume ffi := task&._ffi
    address = _task_join(.handle = task&._access._handle, .size = size)
}

_TaskResultBlock: CStruct = (._bytes: [32]UInt8, ._count: UIntNative)
_task_result_block(.handle: UIntNative, .offset: UIntNative) -> (.block: _TaskResultBlock): CFunction(
    .symbol = "_argi_task_result_block"
) where { no_access() }

_read_task_result_block := (.task: &TaskReceipt, .offset: UIntNative) -> (.block: _TaskResultBlock) {
    assume ffi := task&._ffi
    block = _task_result_block(.handle = task&._access._handle, .offset = offset)
}
