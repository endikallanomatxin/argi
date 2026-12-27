# Concurrency: access authority and execution obligations

## Status and purpose

The [authority rules](resource_authority.md#execution-and-publication)
and the [release gates](0.5.md#architecture-gates) are shared with
sequential code. This note specifies what those rules must allow a library
to express, where the [current API](../description/173_concurrency.md)
falls short and which costs to check. The [progress and retry rules](resource_authority.md#adopted-interface-rules)
are settled. The provider representation, pool, guard and group designs
are implementation proposals. The distinction matters when comparing
the design with the installed library.

The [integration record](safety_consolidation.md#submission-and-recovery)
covers borrowed submission and recovery. The [pair of owners](resource_authority.md#one-challenge-across-all-boundaries)
remains at the sender during the demonstrated loan. That result cannot
establish an owning handoff, a pool implementation or a bound on runtime
cost.

## Ordinary access across executions

Keep one set of [transition rules](resource_authority.md#the-transition-kernel).
A logical execution may move between workers only where its operations
permit migration. Treat a later continuation on the very same OS thread
as a possible source of interference if other work can run in between.

Three questions apply independently to the evaluated value.

1. Can this observation still reach initialized storage in the observed
   generation? Include the backing, the shape or lease on which the
   view depends, and any scoped right used to obtain it.
2. Can this execution perform the operation now? Use the actual region,
   including any indirect effects and the rights temporarily lent out.
3. Is the operation legal in this execution environment? Check isolation,
   required capabilities, affinity and protocols, including those of
   latent cleanup. Serialization alone does not establish affinity.

For ordinary actions on potentially overlapping storage, admit concurrent
readers or a single writing execution. Several mutable aliases within that
execution remain legal. Include address formation, moving, replacement
and cleanup in the checks. Distinguish a read of a handle slot from
access to its referent. Unknown access is incompatible with a possibly
conflicting reservation even if the body returns no value.

### A grant describes a restriction on others

For a loan bind the evaluated footprint, all lifetimes it needs, the
mode, lender, borrower and identity of the obligation. Check the lender
can grant the mode on the **whole** footprint. While the loan is active,
deny incompatible ordinary use through any alias and prevent ending
the protected lifetimes. A worker need not exercise every right it
received. A declared mutable loan still excludes a caller read.

At completion remove only the restriction attached to that identity,
after validating publication, applying the worker's effects and
accounting for subloans. Recompute usable rights from those still held
and the remaining restrictions. No write permission can be manufactured
by joining the last reader. Completing a sibling leaves any conflicting
loan in force. Reentry during the wait still sees those restrictions.

For example, keep writable `p`, lend read views of `p` and `q`, await
the first receipt successfully and write through `p`. The second loan
requires nonoverlap. The function can publish this dependency on its
inputs. Supplying aliases fails there even if the helper joins the
second before returning. With a branch choosing the first receipt to
join, use that same decision for the remaining restriction. An unresolved
decision permits only actions safe in both cases. A stale copy of a
decision cannot authorize access after a subsequent loan.

Keep the implementation sparse. A function without escaping restrictions
can reduce a balanced reservation to its entry demands, actual changes,
prefix accesses and failures. A reservation that escapes is a relation
carried by a responsible value. A call through two mutable references
to one receipt can settle it at most once. Preserve demands against the
rest of the caller's frame even when no conflicting loan is visible in
the callee. See [the finite interface](sparse_effect_graph.md#proposed-finite-interface).

### Moving resources and authorizing cleanup

A moved owner can still have visible aliases to its backing. An old alias
to the source slot cannot start referring to the worker's copy. A saved
view into separately owned backing may still be temporally current.
Reserve every conflicting route for the duration of the handoff and
check the resulting generation before any later use. A hidden dependency
which would block destruction locally also blocks that destruction in
the worker.

Use [operation bounds after erasure](virtual_execution_safety.md).
Two Strings may use distinct payloads and still release through one
allocator. Their byte operations can be independent while cleanup
conflicts. Do not require every allocator to synchronize. Distinguish
a confined provider, a portable provider lent exclusively and a provider
supporting simultaneous release through a protocol. The release operation
may have different requirements from allocation.

The [nominal and structural promises](../core/concurrency/Transferable.rg)
have different audit scopes. The first covers every valid instance.
The second requires checking actual contents, active payload and retained
capabilities, including any result returned to another execution. Neither
replaces a loan, operation-specific access or publication. For a borrowed
computation on a confined owner prefer a bounded view of its data. Sending
the entire owner also needs a legal cleanup route on every applicable exit.

### Pending work in opaque storage

A domain may retain lifetime dependencies conservatively. That union
cannot say which receipt was extracted. Require the exact obligation,
its grant and its publication operation to follow the selected member.
Extraction cannot discharge a sibling task. An empty domain cannot
certify worker completion. Until these properties hold, preserve the
[current restrictions](../description/173_concurrency.md#transfer-and-lifetime-obligations)
on retaining pending loans, including writes through a reference and
retention through a helper. Check the phase at the actual store. Later
completion does not authorize an earlier escape. A completed value still
owes any unclaimed output cleanup.

## Executor independence

**The completion path is part of the abstraction.** The current
[Executor](../core/tasks/executor.rg) virtualizes `submit`.
[Future](../core/tasks/future.rg) still joins, extracts and closes
through the native task protocol. A provider can forward or run inline.
A pool with its own wait queue cannot return an arbitrary job ID and
expect this await path to work. A request also borrows the prepared
packet. Storing that pointer in a queue past submission is unsound.

The application chooses `async#(F)(.args = ...)` or
`concurrent#(F)(.args = ...)` under an assumed executor. Both use `await`
and ordinary cleanup. Evaluate defaults and assumed arguments once at
the submitting site. Retain the explicit
`~` for a moved value. Expose no scheduler-specific Future type, manual
proof of completion or extra FFI input to ordinary users. Keep file,
network, time and allocation capabilities separate. An executor cannot
grant access to System by accepting a task.

### Provider interface

A library needs three distinct responsibilities. These are semantic
roles, independent of how many physical allocations or calls implement
them.

| Holder | Responsibility | End condition |
| --- | --- | --- |
| Typed adapter generated for `F` | Prepare the input. Return it or dispose of it on refusal. Provide validated ingress and result installation. Own the reservation for the typed output and its cleanup after publication | Transfer the reservation to the future, or resolve it before returning the submission error |
| Scheduler | Accept the sealed request once or refuse. Retain a stable invocation with a single right to run. Arrange execution, visibility and reclamation | No worker, queue entry or notifier can still act on released storage |
| Receipt owner | Keep the exact completion operation, its context, lifetime and access requirements and the matching obligation | Authenticate publication once, then release the scheduler resources under the actual disposition rule |

Use a completion capability bound **when the request is accepted**.
The receipt carries the means to wait and to release for its own provider.
Prefer a fixed erased operation interface over a stable provider context,
using ordinary checked captures. A provider may delegate to a different
scheduler, so looking up the current `assume executor` at await is wrong.
Keep the actual state backing the operation alive independently of moves
of the future. Do not borrow the provider's temporary handle slot or
store a self-pointer into the moving receipt. An equivalent representation
can use the submitter's provider only if every forwarded wait and release
is routed by that provider. Compare storage and dispatch costs first.

Provider code needs access to a sealed way to prepare, commit and invoke
work, and bind its matching completion. A public adapter must expose
these operations to external implementers under the same checks as core.
Only the boundary that attests to physical stability, single invocation,
synchronization and final quiescence needs auditing where these do not
follow from checked code. A user-supplied method that merely returns
success, a callback address and a private vtable slot prove none of them.
Keep the existing native path until this binding is expressible. Do not
admit arbitrary constructors of a receipt.

Use the same requirements for the synchronous accesses of submit, wait,
release and cleanup as for any other call. The authority to operate the
control state must remain obtainable while the payload grant is suspended.
A provider lifetime dependency can permit a second submission. A pending
exclusive loan over the entire provider would rule it out. Separate
synchronous queue operations, concurrent scheduler state, per-request
completion state and payload accesses when they really are separate.
If waiting needs a lock held by the worker's caller, or may touch the very
payload it is waiting to regain, moving the wait into a destructor cannot
make the protocol safe.

### One submission with an external pool

1. Prepare the value and output reservation before the first fallible
   handoff. Bind the real entry and layout, including any result cleanup.
   A movable packet must survive a representation move. Reject references
   into a source slot that would cease to exist. An address-sensitive
   payload can instead remain in stable storage under a checked loan.
2. Reserve a queue slot and prepare stable storage while the consumer
   cannot see it. A failure at this point can still refuse. A provisional
   copy has no independent cleanup. Finish any synchronous input read
   before letting the submitting scope reuse the packet storage.
3. Commit authority before making the job runnable. Publish the initialized
   input to the consuming worker. The queue holds only the sealed right
   to invoke, with a matching completion owner outside the queue. Forwarding
   it cannot change the worker, packet, output or grants. Reuse of a slot
   requires quiescence of all old users, including waiters, or effective
   protection against an old handle affecting a later job.
4. The worker consumes that right, runs under the delegated grants and
   initializes the result on return. A wakeup is a reason to check for
   completion. Establish visibility of writes independently of notification.
   Neither a successful input copy nor a finished callback necessarily
   means the scheduler has stopped touching its bookkeeping.
5. The matching wait publishes the worker effects. Release each buffer
   only after its last actual user. Preserve typed output ownership if
   scheduler storage is released first. Deliver it once or compose its
   actual destructor at the disposing execution. The scheduler cannot
   hide that destructor in a `no_access()` native free.

This trace also describes a hard limit. An ordinary opaque collection
cannot hide arbitrary pending work today. Until a protected queue can
maintain the transfer above, a library may use an audited scheduler
adapter with this specific contract. A convincing demonstration must have
an external provider enqueue and complete work without forwarding to the
builtin submission path. Filtering a list of known implementations or
simply adding a thread-pool builtin would not demonstrate independence.

### Failure after progress

| Observation | What remains to do |
| --- | --- |
| Refused before commit | Release reservations. Return the prepared input in a certified refusal for retry, or dispose of it exactly once. A move at the API boundary remains a move |
| Accepted, receipt returned | Move the completion duty and result reservation together. Keep the actual grants suspended |
| Accepted, provider reports failure | Keep the handle if work can still run. A provider promising completion on error must first synchronize. Dispose a published result at the typed boundary. Worker writes may be visible even on error |
| Wait failed without publication | Keep the waitable owner, storage and restrictions. Explicit await can report failure. Current dropping cleanup aborts if it cannot complete |
| Wait succeeded, extraction failed | Preserve publication and the actual output state. Do not run the worker again, reissue a loan or lose an unclaimed owner |
| Worker returned an ordinary error | Transport that value with its own dependencies and cleanup. The scheduler operation itself may have succeeded |
| Request cancelled | Until a provider authenticates non-start or completion retain the duty. Cancellation after acceptance cannot silently become refusal |

The [owned result example](examples/worker_owned_result/README.md)
distinguishes two paths reporting the same submission error. Even plain
`await` performs a [block copy after join](../core/tasks/future.rg)
with a failure edge. A public error that merges phases can expose only
guarantees common to them. Keep the actual phase private for cleanup
and retry. Split the public outcome only if a caller needs to act on
the distinction. In particular **do not implement a sequential retry on
generic submission failure**. A worker that already incremented a counter
would run twice. Retrying a moved argument also requires its actual return.

### What the typed adapter must see

Allow refusal only before the scheduler accepts. Put
the requested progress mode on the sealed offer. Make it observable to
the provider and preserve it on forwarding. The accepting operation must
support that mode. A provider with only the inline adapter must decline
an independent request. A raw provider attests to its scheduling guarantees
at the adapter boundary. The checker verifies use of that adapter and
conservation of the offer. It cannot certify the scheduler's behavior.

Use the following internal outcomes. These are logical distinctions.
An implementation can use existing tags and reservations where they
communicate the same distinctions.

| Provider returns | What must follow in the typed adapter |
| --- | --- |
| Declined before acceptance | Consume the right to start. Confirm that no copy can run or retain the packet. End provisional restrictions. The original prepared owner is still present |
| Accepted with a completion owner | The worker acquired any moved input at acceptance. Install the matching owner in the future, including any result reservation. It may already be ready |
| Failure after authenticated completion | Sender cleanup of a moved input remains disabled. Account for worker changes and dispose of the output under its actual cleanup contract. Return a non-retryable error |

Keep the typed packet at the submitting site until the synchronous
handoff finishes. An erased provider need only return evidence about
that offer. It need not reconstruct an arbitrary value of the input
type. While the offer is out, even a reentrant callback must be unable
to use or clean up the reserved packet. Recording acceptance on return
reports a transfer that has already happened.

On the first arm alone, a retryable API can move the still-owned
packet into a distinct refusal result. The ordinary consuming API can
run its cleanup instead. A refusal with no returned input confers no
retry right. The party retrying rechecks current authority and uses
the returned packet once, without reevaluating defaults or replaying
earlier effects of the submitter or provider. Refusal proves that this
worker did not run. It does not roll back queue statistics or other
synchronous effects.

**Reserve the return path before accepting.** Suppose a child needs a
message that its parent will send after `concurrent` returns. The pool
accepts, then fails to allocate a future. Waiting for the child to
finish in order to report a clean submission error blocks both parties.
Prepare a stable completion context and the means to return it first.
After acceptance, installing the handle must be infallible. A scheduling
fault with outstanding work travels with that owner. An error without a
handle requires actual settlement and cannot rely on waiting for the
submitting continuation. If the task already finished, the third arm
is valid. Apply this constraint to every forwarding wrapper too.

In the current [owned adapter](../core/tasks/future.rg) the success tag,
`_task_output_accepted` and the bound output slot carry different parts
of this information. Replace separate recovery in Safety when these
outcomes follow from the checked provider contract. Keep a runtime
discriminator wherever generated code must decide which destructor to
run. A static receipt cannot select a runtime branch. A status bit
cannot manufacture a matching static receipt.

### Progress and reentry

Keep `async` eligible for inline execution. Use `concurrent` for work
that needs independent progress. These are library entry points following
the distinction in the local Zig reference (`references/zig/lib/std/Io.zig`).
They need no new syntax or second set of worker rules. A consumer blocked
until the submitter sends the first message cannot run inline before
submit returns. A single worker that queues a child and blocks on its
join can deadlock too. For `concurrent` the provider must supply independent progress
under its documented blocking and scheduling assumptions or refuse
before commitment. Do not infer this from `isolated()`, the number of
threads or a permission proof. No general deadlock guarantee follows.

Submission in this mode must be able to return an accepted
handle without waiting for any action that only the submitting continuation
can perform. Once accepted, runnable work must have a way to advance even
if the submitter parks without calling `await`. State the scope of that
promise, including which waits yield capacity and which blocking foreign
calls are excluded. A bounded pool whose last worker wants to launch such
a child must reserve capacity, arrange an independent driver or refuse.
Blocking that worker until capacity appears can prevent even refusal.
Retain this property through erased providers and ordinary wrappers.
It is a provider obligation. The checker can demand the right interface
but cannot prove fairness by inspecting user code.

For divide-and-conquer work where either order is valid, an inline
provider suffices. For interacting workers, choose the stronger interface.
Allow a scheduler to help execute work while waiting only through the
declared callback and reentry boundary. A suspended execution retains its
loans and cleanup obligations. Never make an open container, unfinished
replacement or held protocol invariant accessible to a reentrant callback.
Require explicit affinity evidence before resuming on a different physical
thread. In particular a serial queue can migrate and a single thread can
reenter. Neither property implies the other.

Keep the current joining cleanup policy only for providers supporting
that wait at every possible drop site. If cleanup may block a sole worker,
require a scope that joins while it can drive progress or reject that
provider for this use. Detached work requires its own surviving completion
owner. Dropping an observer cannot create one.

## Scoped work without one proof per task

The first target for data parallelism is a library operation on an
initialized mutable view with a callback on a subview. Start with plain
elements. The implementation uses one checked split, processes disjoint
parts, synchronizes and closes the split. Users write a callback and
supply capabilities, without exposing receipts or describing indices.

* Use a split of a single evaluated parent at one validated boundary.
  The two children cover disjoint logical segments and corresponding
  extents. Check layout, overflow and any shared mutable metadata too.
  Two independent calls to [slice](../description/161_lists.md) prove
  containment only. Keep an existing whole-view alias. Its overlapping
  accesses must conflict until the relevant loan ends.
* In the recursive step submit one child, process the other and join
  on every returning path. Nest child grants inside the parent. Allow
  exact delegation of the required executor capability under its own
  concurrency contract. A portable payload alone cannot authorize
  concurrent submissions through a shared mutable provider.
* Rebind the same parent and child roles at a recursive edge. Require
  the step to return the delegated footprint without outstanding child
  duties, preserving the promised element state and bounds. Check
  callback captures independently. Two disjoint writes can still race
  through a shared counter or provider. The proof covers arbitrary
  runtime depth without creating a static role per element.
* Empty views carry no element borrow. A zero-sized **live element** can
  still carry a cleanup duty. Structural mutation of the collection or
  resetting the arena while a child depends on it must fail even when
  the payload bytes are disjoint.

An arbitrary fan-out loop that accumulates futures requires more.
One possible extension is a scope that retains exclusive administration
of a partition, lends from its remainder and discharges all child
obligations through a verified drain. Keep the whole affected footprint
unavailable outside the scope until completion. This loses early access
to finished fragments, but avoids tracking an unbounded set of individual
permissions. A count of completed jobs, a timeout and empty queue state
cannot justify returning the partition. Preserve the current restriction
on outstanding loans across iterations until that proof exists.

## Cost of the execution interface

The [native adapter](../core/platforms/shared/task.c) currently allocates
a task and two aligned buffers even for inline execution. Preparation
copies the input and clears the output when nonempty. The owning path
also reserves an output record. The [plain result path](../core/tasks/future.rg)
fetches up to 32 bytes per block and copies them into local storage.
For a result of `n` bytes the normal full-block path uses `ceil(n/32)`
block calls before compiler optimization. The threaded path adds a
thread per task. These are source-level costs, not elapsed measurements.

Require a comparison of direct call, typed inline, erased inline, native
thread and reused worker on empty work, small arithmetic, a large result
and partitioned memory. Record actual allocations, bytes copied and
zeroed, dispatches, waits, worker starts, retained storage and throughput
as task size and concurrency vary. Include refusal, dropping an unclaimed
result and a saturated pool. Separate scheduling from payload cost. Keep
the direct call as a cost reference even though it has weaker semantics.

A viable interface must allow eager completion without mandatory heap
allocation for small inline values and pooled execution without one
OS thread per job. Consider caller-provided temporary storage for an
eager result and a stable reservation only for escaping work. A result
containing an interior reference to the temporary would prevent that
move. A deferred caller must never retain the eager pointer. Keep loan
release tied to the public guarantee even for a fast implementation.
If erasure forces per-task allocation or an extra copy for every
provider, revisit the result interface before optimizing the runtime.
Do not require a runtime permission table, reference count or scan of
live tasks for ordinary access.

## Synchronization and ownership transfer

Treat a protected payload as an invariant with an explicitly authorized
way to open it. This is the same problem as an opaque member, with the
additional requirement of real synchronization across executions.

* **Enter sharing.** Encapsulate the actual protected footprint under
  sufficient authority. Retire conflicting ordinary routes before sharing.
  An embedded reference to external memory needs a separate account.
  Locking a pointer slot does not lock its referent. A copied `$$&T`
  can invoke only its audited concurrent interface.
* **Acquire.** An audited successful acquisition establishes exclusion
  and visibility and binds a temporary access right to the acquisition,
  payload and actor. The guard owns release. A failed try acquires
  nothing. Only routes derived under the grant can use it, even in the
  same execution. Existing unrelated aliases cannot borrow that right.
* **Use and release.** Permit sequential aliases derived from the guard.
  Restore the payload invariant, account for any moved children, exclude
  pending subloans and revoke every derived route before unlocking.
  Reacquiring creates a fresh right even if the payload generation is
  unchanged. After interference retain only facts guaranteed by the
  invariant. A saved pointer field is not evidence that the next holder
  finds the same target.
* **Recover ordinary access.** Require the original recovery right and
  quiescence of all users of the shared generation, including guards,
  wait registrations and escaped work. Revoke the shared generation.
  This transition is distinct from unlocking one acquisition.

A first library interface can keep the protected operation inside a
checked callback. Returning a movable guard additionally requires its
release authority, affinity and derived borrows to survive moves and
every cleanup exit. Reject suspension under a guard unless the protocol
permits the resulting reentry, blocking and migration. A semaphore
permit alone never grants write access to shared payload. An atomic flag
alone never establishes the validity or custody of an adjacent object.

A channel combines protected storage with the [member rule](resource_authority.md#a-population-of-live-values).
Before enqueue commit the sender still owes the message. After commit
the queue owes it, even if acknowledgement fails. Receiving transfers
it to one consumer. Closing must resolve queued, in-flight and refused
messages under the authority of the actual disposing execution. The
queue's synchronization says nothing about whether a particular message
can leave its origin. A retryable failed send must return the actual
message or prove it was retained by the sender.

## Waiting, cancellation and scheduling

Keep waiting independent of backend policy. Distinguish the roles of a wait
source, an owned registration, a wake handle and the current execution's wait
context without committing to four public types.

A notification is neither successful acquisition nor proof of completion. The
protocol needs try, register, recheck, park, notify and retry semantics that handle
lost wakeups, duplicate notifications and contention. Registration ownership must
remain valid while a notifier can access it. Cancellation racing with notification
must safely remove or retire the registration.

Start with cooperative cancellation. Three events can happen at different
times.

```text
cancellation requested != execution completed != resources reclaimed
```

A running worker may still use its resources after a request. Ordinary exits
should perform cleanup. Cancellation must not free storage prematurely. Define
which waiting and queue operations preserve progress when cancelled.

Keep native threads as the initial backend without choosing stackful green
threads or stackless transformation yet. First specify a backend-neutral wait
interface. Green threads would additionally require suspended-stack lifetimes,
cleanup, context switching, migration constraints and adapters for blocking FFI.
Do not promise transparent suspension for arbitrary foreign calls or introduce
async function annotations merely to settle the runtime representation early.
Any future scheduler must implement the same [progress contract](#progress-and-reentry).

Atomic access, publication and permission to use ordinary data are separate.
Future memory-order APIs and audited shared-storage protocols must preserve that
distinction. Publication, protected observation, retirement and deferred reclamation
are useful later tests of the model. Allow delayed destruction of retired
storage and leave general lock-free correctness outside the checker.
Validate trusted runtime protocols with native race instrumentation and bounded
interleaving exploration where practical, beyond checking final test values.

## Limits of the claims

Use the [bounded design experiment](../tools/RESOURCE_AUTHORITY_MODEL.md)
as a source of counterexamples. A permission simulation assumes the
physical synchronization it models. To claim support for a real adapter,
identify what publishes the input, establishes the worker's view, orders
output reads and prevents access after reclamation on every platform.
Include failed start, notification races and cleanup. The same applies
to OS resources and callbacks invisible to ordinary memory access bounds.

Keep general race freedom, arbitrary native code, starvation freedom,
automatic lock-order proofs and arbitrary weak-memory algorithms outside
the claim. VM support for storing a capability descriptor is separate
from VM support for invoking its native-only methods. Do not require
executing or eagerly compiling a native scheduler to check an unrelated
System capability.

## Acceptance cases for the design

These describe required outcomes, not settled source syntax:

| Case | Required result |
| --- | --- |
| Two mutable aliases used sequentially in one domain | Accepted |
| Exclusive concurrent loan followed by caller access through another alias | Rejected until certified completion |
| Two concurrent read loans | Accepted while incompatible writes and destruction remain unavailable |
| Owner destruction may mutate an unsynchronized allocator also used by the caller | Rejected without exclusive authority or a verified synchronization guarantee |
| Access through an erased virtual contract | Preserves the same access and resource obligations |
| Completion returns authority and an owning result | Restores only matching permissions; never stale generations or consumed ownership |
| Two workers mutate partitions of one buffer | Accepted only with preserved evidence of nonoverlap; whole-buffer aliases remain restricted |
| Serialized handlers access shared mutable state | Requires certified nonoverlap, separately from thread affinity and suspension/reentry |
| A resource is destroyed in another domain | Checks that operation's cleanup policy, including concurrent or delegated release |
| Semaphore permits or atomic flags coordinate work | Grant no unrelated ordinary-memory authority |
| Retired storage remains visible to protected readers | Reclamation waits for the protocol's reader obligations, not only one task's join |

Extend these with nested aggregates, unknown aliases, opaque storage, wrappers,
failed submission, discarded results and cancellation. A useful design must make
these outcomes follow from common rules rather than per-abstraction exceptions.

For the common counterexamples and deletion criteria use the
[architecture decision](resource_authority.md#what-should-disappear).
Require the [execution cost comparison](#cost-of-the-execution-interface)
alongside any claim that a scheduler is interchangeable.

## References for further investigation

These are design references, not a decision to adopt their full models:

- [Pony reference capabilities](https://tutorial.ponylang.org/capabilities/reference-capabilities.html): mutable aliasing within confinement and isolation across boundaries.
- [Swift region-based isolation, SE-0414](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0414-region-based-isolation.md): contextual transfer using alias-connected regions.
- [Rust Send and Sync](https://doc.rust-lang.org/nomicon/send-and-sync.html) and [scoped threads](https://doc.rust-lang.org/std/thread/struct.Scope.html): transfer guarantees and bounded borrowed execution.
- [Go Mutex](https://go.dev/src/sync/mutex.go): the runtime synchronization contract.
- [Rust Waker](https://doc.rust-lang.org/std/task/struct.Waker.html) and [Tokio select cancellation safety](https://docs.rs/tokio/latest/tokio/macro.select.html): notification, registration and cancellation concerns.
- [Zig 0.16 release notes](https://ziglang.org/download/0.16.0/release-notes.html) and the local `references/zig` checkout: typed task adapters and alternative I/O/wait backends to investigate.
- [Rayon scoped work](https://docs.rs/rayon/latest/rayon/fn.scope.html): data-parallel partitioning and bounded task lifetimes to investigate.
- [Boost.Asio strands](https://www.boost.org/doc/libs/latest/doc/html/boost_asio/overview/core/strands.html): serialized execution as a separate design case.
- [Seastar SMP](https://docs.seastar.io/master/group__smp-module.html): shard-owned resources and cleanup policies to investigate.
- [ThreadSanitizer](https://clang.llvm.org/docs/ThreadSanitizer.html) and [Loom](https://docs.rs/loom/latest/loom/): runtime race instrumentation and bounded protocol exploration.
