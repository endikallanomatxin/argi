# Ownership transfer and static safety evidence

The type defines the interface and physical representation. Value facts describe
guarantees of the current contents. Safety state authorizes the operation at
the point where ownership crosses an execution boundary.

A nominal type's owner may publish Transferable when the guarantee holds for
every valid value of that type. The guarantee covers use and eventual cleanup in
the receiving execution. Temporal dependencies, pending loans and cleanup
ownership remain separate obligations. A type guarantee grants no permission to
transfer a reference to the type.

For structural transfer, verify the actual fields and active payload,
including erased release capabilities. Compare two values of the same
nominal type using local and concurrent providers. Track changes after
replacement, alias reassignment and joins. The compiler must not infer the
capability from a library field number, type name or raw address.

The [two-owner control](../tests/feature_tests/concurrency/477_owner_capture_loan/main.rg)
passes a stored reference in an ordinary argument record. Both owners
stay with the sender. Destroying the other owner during execution works
with independent captures and [fails on an alias](../tests/feature_tests/concurrency/478X_owner_capture_alias/main.rg).
This tests loan scope across storage and erasure. Ownership handoff needs
the additional acceptance transition below.

## Native input handoff

The current task adapter copies its input bytes before attempting to start the
worker. For an owning input, treat this copy as provisional until acceptance.
Certified refusal discards any provisional bytes. The submitting scope
must either destroy the prepared owner or return it explicitly for retry.
Acceptance authorizes exactly one worker to consume the copy and ends
the submitting scope's cleanup responsibility for the moved input.
Inline submission follows the same
ownership rule, including when the worker has already completed on return.

The acceptance proof must originate at the authenticated handoff, currently
the native adapter. Use the [same outcomes](concurrency.md#what-the-typed-adapter-must-see)
for an independent provider. Carry the proof through `TaskRequest` and
executor results so a provider cannot
manufacture acceptance, submit a request twice, or disguise acceptance as a
failure that would reactivate sender cleanup. The receipt retains execution
loans until completion. Its lifetime and the actual result's transfer evidence
are separate from ownership of the request input.

In particular, an error from `submit` can follow acceptance and completion.
The [example provider](examples/worker_owned_result/main.rg) can run the
request inline, close its receipt and then report failure. The
[execution rule](resource_authority.md#execution-and-publication) requires
the disposition of an accepted result in that case. No pending execution
remains, but the submitting scope cannot clean the input a second time.
Keep that path separate from refusal before acceptance. No error code
alone permits retry.

The worker's cleanup can end structural subobjects of its owned input.
Following a stored reference crosses the boundary of that backing and
still requires preservation of any external loan. Compare an exclusive
loan of a String (concurrency fixture 433) with a worker removing an
element from a RingBuffer. Access to the receiver alone may not cover
hidden storage or release effects.

## Returning an owned result

A fresh output slot begins vacant. A byte copy or zero fill cannot satisfy
initialization or transfer custody. Preserve actual post-move fields,
dependencies and release evidence when a worker changes an input and
returns it. Reject an escaping borrow into the worker frame. Preserve
dependency on a caller or provider that must outlive result cleanup.

Certified completion allows one extraction or destruction in place.
A failed join cannot authorize either. Check dropping an unclaimed result,
a moved future and repeated await. Verify the execution that runs latent
cleanup has the required access, including on an error path.

## Controls

Use the [owned result](examples/worker_owned_result/README.md) and
[owned String](examples/worker_owned_string/README.md) cases to distinguish
request acceptance, actual publication, recovery and discard. Keep
negative programs compile-only. Compare direct, inline and worker calls.
Include an erased provider whose allocation operation is transferable
but whose release operation is local. Compare access through the retained
capability before and after a conflicting loan. Measure representation
and dispatch costs only at equivalent coverage.
