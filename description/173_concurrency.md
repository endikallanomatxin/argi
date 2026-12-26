# Concurrency

The current interface supports restricted borrowed task inputs. General resource
transfer and execution requirements remain under design in
[the concurrency proposal](../plan/concurrency.md).

Argi's concurrency model builds on ordinary function identities and explicit
capabilities. Function metaprogramming generates a task specialization from a
function and a prepared input record. An executor schedules erased tasks through
a monomorphic interface; it does not absorb Network, FileSystem or other System
capabilities.

## Transfer and lifetime obligations

Moving a value transfers its cleanup responsibility. It does not by itself
establish that the value, its destructor or its retained capabilities can be used
from another thread. In particular, an Allocation can retain an allocator's
deallocation evidence, and a nominal owner can retain thread-affine foreign
state. An implicitly copyable value is not automatically thread-transferable.

Task inputs may contain references to recursively plain, reference-free data.
The caller retains the backing storage until completion. Each readonly reference
lends read authority; each mutable reference lends write authority, even if the
worker itself performs fewer accesses. Multiple readers may coexist. A pending
write loan blocks caller reads and writes; any pending loan blocks incompatible
writes, destruction, replacement and ending the backing lifetime. These rules
follow aliases and calls, including wrappers. A loan must end within the loop
iteration that created it.

A direct reference access without a tracked target has an unknown physical
footprint, not an empty one. Such a read remains compatible with pending read
loans; a write conflicts with any pending loan, and a read conflicts with a
pending write loan. A lifetime anchor or trusted raw-reference construction
alone does not establish separation from those loans.

`is_borrowable_data(.type = T)` recognizes plain nonowning input records and
arrays with eligible reference leaves. Referents must be recursively plain and
reference-free; destructors, raw pointers, callbacks and virtual handles are not
eligible, and choices containing references are unsupported. Task results must
satisfy `is_plain_data`. Unsupported input or result types return
`unsupported_task_value` before a worker is created. These shape queries do not
by themselves grant access authority or transfer an owning resource.

A receipt identifies each pending execution and its actual storage generations.
Successful join publishes the worker's writes and completes only that execution's
loans. Failed submission creates no pending loan, while failed join retains it.
When two tasks borrow the same storage for reading, joining either task leaves
the other task's read loan in force. A scope-exit destructor that writes to
that storage through a virtual provider therefore needs both tasks to have
completed. The rule follows the destructor's actual access even when the
owner being dropped occupies a different slot.
After conditional control flow, each execution whose loan could still be
pending constrains the next access. Branches may await both readers in
different orders. Awaiting one reader in each branch leaves a possible
conflict at the point where the branches meet.
Pending execution receipts cannot be stored in user opaque containers until those
containers can carry their obligations. This includes receipts nested in records
or choices and retained through helper calls or fallible collection insertion.
Moving through a reference, including a field of a referenced record, must be
checked at the opaque ownership transition itself. Ordinary writes through opaque
slot pointers are subject to the same rule; lifetime summaries cannot substitute
for the missing completion protocol.
Possible cleanup on an error path does not certify completion on a path that
retains the receipt. Completed futures and tasks without borrowed inputs may
still be stored in collections. The model does not promise general
data-race freedom or exclusive mutable references. Helpers that start tasks may
have inferred nonaliasing preconditions: a local access can be valid when its
argument is disjoint from a task's loan, and invalid when those inputs alias.
These obligations propagate through wrappers and reference fields and are
checked at each caller. Completing the helper's own task before accessing the
referent removes that conflict. Erasure cannot hide an undeclared obligation.

Summarized may-access effects
are checked against entry authority before applying final completion guarantees.
Without an ordering proof, a helper that both completes a task and accesses its
loaned storage is conservatively rejected; completing in a separate earlier call
restores authority for subsequent calls. Unbounded erased calls still have a
known caller-side authorization gap; see the [design investigation](../plan/virtual_execution_safety.md#implementation-map-and-confirmed-gaps).
Atomic cells synchronize their own native operations without authorizing unrelated
value transfer.

Workers use an isolated callback signature, checked over all resolved reachable
bodies. They cannot access mutable module storage, module globals containing
references or owners, or unknown foreign, indirect or virtual targets. Immutable
plain globals remain available. The mutable-global restriction includes reads,
writes through helpers and effects of selected cleanup. Plain input and output
types alone do not establish isolation.

Raw context pointers and callback addresses establish no safe-reference validity
or lifetime facts. The bundled worker's trusted borrows are bounded by its
invocation: the native adapter owns correctly sized and aligned buffers until
the worker returns. Inputs permit only plain referents, and results prevent
borrowed leaves or destructors from escaping that boundary. A private
ingress operation reconstructs the checked nested reference facts for the worker.
The private callback argument binds its invocation identity to both buffer
addresses, sizes and alignments. Ingress checks the input layout, and the worker
checks the result layout before initializing it. This descriptor is supplied by
the audited adapter, not constructed from an application-supplied address.

## Access effects

Access requirements are separate from validity and final initialization state.
Reading a referent requires read authority; writing, consuming it or ending its
generation requires write authority. Writing an unchanged value still counts as
a write. Multiple mutable aliases within one sequential execution remain valid.

Effects propagate through ordinary calls using caller-relative input paths,
including references stored inside by-value records. Global access and selected
cleanup effects are transitive. Calls whose effects are not bounded, including
virtual calls with only lifetime contracts, retain unknown access effects;
an empty lifetime contract does not establish absence of memory access. Such
unknown calls are rejected while any pending execution retains caller storage
loans, before applying completion postconditions. A pending task with no borrowed
storage does not impose this restriction.

The compiler infers conservative may-access effects in safety summaries and
rejects mutable-global access from isolated callbacks. Task loans use the declared
reference capability, rather than narrowing authority to a worker's inferred
minimum effects. Virtual contracts can publish checked `reads`, `writes` and
`no_access` bounds for reference inputs, known field paths and mapped captured regions;
see [access bounds](134_virtual_types.md#access-bounds). Wrappers preserve receiver
and captured-region identities, including symbolic receiver references. Deeper
reference mappings, affinity and owning resource transfer remain open work. A bound on ordinary
memory accesses is neither a synchronization guarantee nor thread-transfer permission.

## Exclusive execution witnesses

A library can suspend its ordinary access to initialized plain storage
before handing control to an external execution protocol. This example
exercises the refusal path, where no worker started.

```rg
value :: Int32 = 1
slot ::= $&value
witness ::= execution_begin(.storage = slot)
-- No borrower was started. The caller still owes completion.
trusted_execution_complete(.storage = slot, .witness = ~witness)
slot&= 42
```

Each begin issues a distinct move-only `ExecutionWitness`. A copy of the
address can identify the loan but cannot read or write the suspended
storage. The witness may travel through ordinary functions. Its private
Void field carries no runtime identity. Its destructor performs no join
and abandoning an outstanding loan is invalid.

A library can keep the address and witness in private fields of one
move-only record. Its public API can return the record and consume it
on explicit completion. Moving the record preserves the original loan.
Reading the address field does not require access to the borrowed bytes.
The [library example](../tests/feature_tests/concurrency/469_execution_witness_library/api/main.rg)
uses a local owner to unpack the record. It never starts a worker.
A library that does start one must synchronize before completion.
Implicit cleanup cannot currently complete the loan.

The caller of `trusted_execution_complete` must guarantee that no borrower
started or that all borrower accesses have ended and their effects have
been synchronized with this execution. The storage must remain live and
initialized in the same generation. Cancellation, returning from a launch
call or merely possessing a witness proves none of these facts. A false
promise can cause a data race. The checker verifies the exact pending
identity and consumes the witness before ordinary access resumes.

Neither operation launches a worker, grants a callback access to arbitrary
memory, nor implements synchronization. The initial interface covers one
exclusive loan. It cannot certify native task acceptance, shared readers
or transfer of an owner.

## Futures and executors

```rg
double := (.x: Int32) -> (.result: Int32) { result = x * 2 }

main := (.system: System) -> () {
    provider ::= ThreadedExecutor(.ffi = system.ffi)
    assume executor ::= Virtual#(Executor)($&provider)
    future ::= unwrap_or_abort(.value = async#(double)(.args = (.x = 21)))
    result ::= unwrap_or_abort(.value = await($&future))
    if result != 42 { abort }
}
```

`async#(F)` uses the function's complete input record and produces a
`Future#(result_of#(F))`. Normal argument completion evaluates defaults and assumed
inputs in the caller. Use `prepare_args#(F)` when preparing the record separately.
`await` joins and copies out the result once; a second extraction returns
`already_awaited`. A function's own fallible result remains nested inside the
execution result. Zero and multiple outputs follow ordinary result conventions.

Native extraction copies initialized result bytes by value into aligned local
storage after join. It does not reconstruct a reference to the native output
buffer from its address. This keeps extraction compatible with other pending
loans without granting general authority over foreign memory.

Future is move-only. Native stable buffers stay at the same addresses when the
Future moves. Dropping it joins before releasing those buffers, including when
the result was never awaited. A join failure retains native storage; explicit
await reports `task_join_failed`, while cleanup aborts rather than abandoning a
running worker. Launch or allocation failure reports `task_start_failed`.

Create a provider with `ThreadedExecutor(.ffi = system.ffi)` and explicitly
assume its virtual Executor handle. This initial backend creates one OS thread
per task. It has no worker pool, cancellation or task groups and currently runs
only in native execution.

`InlineExecutor(.ffi = system.ffi)` executes synchronously without an OS worker.
It uses the same stable buffers and one-shot result extraction. The common
Executor contract retains loans until await or cleanup even when work has already
finished. Application-defined executors can call
`execute_inline(.request = ~request, .ffi = ffi)` to consume an opaque request
without gaining access to its callback or layout fields.

Executor has one monomorphic submit operation. Its move-only TaskRequest
binds the callback, source borrow, layout and outstanding grants before
erasure. The sealed request carries a single static obligation. A provider
can forward the entire request with `~request`, drop it before starting, or
submit it once. It cannot change the worker or the packet. Store it in a
lexical owner before any fallible preparation that could require cleanup.
A foreign holder may invoke a callback repeatedly, so a callback's reachable
body cannot consume a `once` function.

Executor's associated `state` region bounds submission writes. A forwarding
implementation maps that role to the actual captured provider state. The
submit contract requires `carries_execution(result, request)` on success
and `completes_execution(request)` on failure. Native submission reads the
packet synchronously. Its copy releases the source storage while the
original captured grants stay suspended. TaskReceipt owns completion and
cleanup. Futures reject a different typed worker with `executor_mismatch`.

Rejection before start returns the packet and capture grants. The native
adapter guarantees that failed start leaves no worker. After acceptance
the handle inside the receipt is the only join operand. Completion waits
for that worker before restoring its suspended grants. Closing another
receipt, seeing a numeric handle or failing to synchronize cannot return
them. The runtime keeps the joined buffers until release. These are
audited guarantees of the native adapter. A contract alone cannot prove
OS synchronization.

A named access mapping to a `Virtual` field selects its erased receiver, while
reading the handle itself remains a separate access. Such a mapping does not
include the virtual's other named captured regions. The checker preserves this
distinction through delegation and functions returning virtual handles.

## Implementation boundary

Function identity parameters, signature queries, argument preparation and packed
invocation are implemented; see [compile-time computation](50_comptime.md).
Generic Runnable conformances can generate monomorphic virtual methods for task
specializations using ordinary language code.

The private native runtime provides joinable POSIX and Windows threads. Native
tests exercise a generated Argi callback on a worker, scalar argument/result
transport, joining, write publication, and rejection of destruction before join.
The native handle has one owner and its operations are serialized. Destruction
does not detach or implicitly join a thread. A failed join leaves the handle live.

Owning payloads and general cross-thread resource contracts are not yet
implemented. The next steps are recorded in
[the concurrency plan](../plan/concurrency.md).
