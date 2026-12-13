# Sparse compositional effect graph

A summary denotes a pair (R, V). R relates entry states to normal exit
states; V relates entry states to reachable safety violations. In execution
order, composition gives R₁ ; R₂ and V₁ ∪ (R₁ ; V₂). Identity has the
diagonal normal relation and an empty violation relation. Choice joins each
relation separately, with branch guards carried in the state when needed to
retain correlations. Divergence and ordinary abort have no normal exit, but a
violation that precedes either must still be represented. This is a specification
for the graph, independent of how any node is encoded.

## What to represent

Use typed storage projections for slots and region footprints for potential
interference. Values held by slots can carry observations tied to a generation
of a region. Custody determines destruction, while authority controls access
and can be suspended independently of both custody and generation. Dependency
edges retain links to observations or authority needed by derived values.
An overlap query operates on the storage footprint, including layout overlap and
opaque domains. A slot ID by itself conveys no separation guarantee.

The first useful edges are versioned reads and updates of these properties,
plus reachability dependencies for guards, checks and terminal exits. A move
updates custody and the relevant observation validity even if a later move
returns custody to its original position. A Virtual contract should expose
the same boundary properties, so substitution can include captures and a
receiver footprint without consulting implementation bodies at the call site.

## Local composition hypothesis

Index the entry and exit ports by semantic property and retain dependencies
from ports to their users. Rewriting consumes adjacent operations on a property
when it preserves both normal transitions and reachable violations. Seed the
worklist with changed links, and enqueue users when a rewrite changes a
producer. This can skip an unaffected interior only if the reduction rules are
local, both interiors are already reduced, and instantiation preserves the
premises of the interior rewrites. A successful splice alone gives none of
these guarantees.

If instantiation merges previously separated footprints, a stitch needs to
invalidate the affected separation certificates and recover original ordering.
Retain ordered witnesses behind conditional reductions, or store a guarded
fast path with an ordered fallback. Compare both against a conservative
initial approach that forms alias components before reducing. Forcing all
effects through one memory or reachability token could hide all independent
work; separate total operations whose outputs have no control dependency from
operations that constrain reachability.

## Design constraints from the literature

- GPG composes memory updates and reduces indirection, with ordering and
  intervening updates constraining strong updates and elimination. This
  motivates retaining alias and traversal witnesses. Argi also needs custody,
  authority and failures before return. [Gharat, Khedker and Mycroft](https://www.microsoft.com/en-us/research/publication/generalized-points-to-graphs-a-precise-and-scalable-abstraction-for-points-to-analysis/)
- The micro-transformer approach uses locality to factor summary construction.
  Apply the idea where an operator has a sound footprint and frame rule.
  Separation that depends on a caller cannot be assumed during inference.
  [Yorsh, Yahav and Chandra](https://research.ibm.com/publications/generating-precise-and-concise-procedure-summaries)
- Open graph composition suggests explicit interfaces and boundary-preserving
  rewrites. Interaction nets motivate redex discovery via adjacent ports.
  Argi's shared values and conditional aliasing do not inherit interaction-net
  locality or confluence by construction. [Dixon and Kissinger](https://arxiv.org/abs/1011.4114)
  [Lafont](https://doi.org/10.1145/96709.96718)
- MemorySSA exposes def-use and uses alias queries to refine clobbers. Its
  conservative memory chain is a useful context for unresolved interference,
  with indexed region dependencies preferable when separation is known.
  [LLVM MemorySSA](https://llvm.org/docs/MemorySSA.html)
- Trace theory justifies exchanging independent actions once the independence
  premise is established. Here even disjoint footprints can interact through
  reachability. Effect quantales motivate ordered composition, joins and
  iteration, while the implementation still needs a bounded abstract domain
  and a coverage test for the fixed point. [Mazurkiewicz](https://www.mimuw.edu.pl/~sl/teaching/22_23/TW/LITERATURA/book-of-traces-intro.pdf)
  [Gordon](https://arxiv.org/abs/1808.02010)
- IFDS exploits distributivity over finite fact sets and matched call/return
  paths. Sparse tabulation is an option for an independently distributive
  subproblem. A strong update conditional on aliasing and initialization of
  different facts does not in general distribute over individual fact unions.
  [Reps, Horwitz and Sagiv](https://www.cs.odu.edu/~cmo/classes/old/cs791sp05/readings/RepsHorwitzSagiv95.pdf)

## First experiment

The Zig test module reduces finite unary updates into indexed boundary entries.
The sparse product accepts only total updates on certified separated partitions.
Non-total updates and port collisions are rejected before mutation. The ordered
unary oracle separately checks aborts and distinct violations. Tests enumerate
the input states and triples of the sample operations, and touch one existing
key in a map containing 8,192 entries. The counter measures successful existing
boundary updates. Insertion still scans incoming entries and hash map growth
may relocate existing storage.

The experiment has no graph interior or deferred substitution yet. The next
discriminating test is a shared ordered fragment whose substitution merges two
ports. Compare retaining a witness for that fragment with reducing it only
after alias classification. Measure boundary preparation, copying, index
growth and semantic revisits independently before building a general-purpose
graph builder. A finite unary leaf establishes neither whole-program
convergence nor the precision of joins for correlated choices.

## Substitution experiment

Two ordered fragments can have identical reduced boundaries and yield
different results after identifying two ports. For example, compare
fill(a); fill(b); clear(a) with fill(a); clear(a); fill(b).
Both publish clear(a) and fill(b) under separation. When a and b identify
the same partition, the first leaves it vacant and the second occupied.
Consequently, a generic substitution into a product of port summaries
cannot recover the result from that product alone.

The witness experiment stores immutable steps per port with fragment-wide
ordinals. Specialization indexes ports by their instantiated partition and
copies and sorts steps only for groups whose ports collide. Singleton groups
use their precomputed transfer. This costs a scan over the incoming
interface and sorting linearized witnesses for collided groups. Retaining
witnesses requires space proportional to the original operations in this
experiment. Repeated composition needs either witness sharing, a bounded
alternative for the alias-sensitive fragment, or an earlier proof of
separation. Deferring all reduction until classification avoids storing both
forms but revisits every incoming operation on each instantiation.

The test compares both orderings against direct Boolean execution across
all assignments of three ports to two partitions and all four entry states.
It also checks that a fully separated instantiation replays zero steps.
The result applies to total unary effects and exact partitions. A
non-total operation introduces reachability dependencies across otherwise
disjoint groups, and a may-overlap footprint cannot be treated as an exact
partition.

## Last-writer reduction

An unconditional overwrite with no observations, checks, ownership changes or
other effects can discard every earlier overwrite of the same symbolic port.
Under any exact alias partition, the last write to a concrete region is the
maximum over the last writes of the ports mapped to that region. This yields
an alias-stable reduction in one scan, with one value and ordinal per written
port and no replay or sort. Identity is represented by an absent entry.

This rule can apply to an independently justified property of a compound
operation. It cannot erase the complete operation if intermediate
observations, generation changes or authority transitions remain relevant.
For example, interleaving a toggle on one port between constant writes to
another makes its position relative to the surviving write relevant after
the ports merge. The fallback witness remains necessary for the general
unary experiment. Ordinals in this test are local to one fragment;
maintaining relative order across repeated composition is still open.

The exhaustive Zig test covers 46,656 six-write sequences, all five alias
partitions of three ports and all eight initial states. It compares with
direct writes into a concrete array instead of replaying the reduced effects.

Repeated composition now uses a dense array of surviving writes and a
region-to-node index. A write moves its node to the tail using 32-bit links.
This encodes relative order without counters that grow with call depth.
Stitching traverses the incoming survivors in order and updates only their
mapped regions. A newly discovered alias is handled by the same update rule.
Per-write work is expected constant with hashing and amortized array growth;
the destination needs one node per written region. The caller supplies the
boundary substitution, and scanning that boundary remains linear in its size.

The repeated test composes the same fragment 10,000 times and checks that
it retains three nodes, then merges ports with conflicting writes. The
exhaustive test now exercises this representation in place of ordinal
selection. This bounded update domain still has no reads, conditional
execution, or observations, so it remains one reduction for the larger graph.

## Reachability between write sets

A failing read separates two write sets. Stitching can fuse the writes before
the call with the callee's first write set. The read then sees the fused state,
and its failure prevents the following writes. The test validates the same
callee under all four substitutions over two regions, with all four initial
states. Aliasing a write with the checked region changes whether the test
reaches the remaining effects.

This is a conservative graph ordering rule. It avoids crossing an unresolved
check, including with a supposedly disjoint write that could affect state on
normal return. Each unresolved check still adds a segment. Reducing that
growth requires representing obligations and their data and reachability
dependencies, so a proved or redundant check can be removed and its adjacent
write sets fused. Any proof based on separation must survive later
instantiation before that rewrite can be published.

Two local rules now remove checks at a seam. A check of the destination of
the final write succeeds if that write sets it occupied. The proof survives
any later identification of ports because the write remains final. A check
repeated immediately on the same region is redundant on normal continuation
of the first. Both cases leave the following write set open for fusion.
An intervening vacant write through a different port blocks the first proof:
the second port may alias the checked region after another substitution.

The tests compose 10,000 writer/reader pairs into one write and no checks,
then insert an intervening write and verify that the retained obligation
fails precisely when the two ports coalesce. These rules bound that repeated
composition pattern. They do not establish a finite transformer domain for
arbitrary interleaved checks and writes.

## Finite closure oracle

For a fixed finite interface, a row of the reference relation contains
normal outcomes and reachable terminal events for one entry state.
Composition forwards only normal outcomes into the next relation.
Terminal events remain visible even if subsequent composition removes
all normal exits. Join is set union and coverage is row-wise inclusion.

Iteration starts at identity and adds one-step extensions until the
current relation covers its extension. Strict growth adds at least one
entry/outcome pair, so the interface bounds the number of such steps.
Monotonicity then ensures coverage of every later iteration. The Zig test
enumerates all 1,024 binary-state body relations and checks the result
against direct graph reachability. It also checks a violation discovered
only after the second iteration and propagated through an empty
continuation.

The relation is an oracle. Materializing it across disjoint regions would
take the product of their states. A graph solver needs to retain those
components separately where the effect's choice and reachability
dependencies permit it, and bound the interface of the components it
cannot separate.

## Closure without a state product

The checked overwrite fragment has a stronger bound than the finite oracle.
For any exact substitution and any entry, a successful execution assigns
each written region its final constant and leaves all other regions unchanged.
Call this output W(s). W is idempotent. Running the body on W(s) either
fails, or returns W(s) again. The closure therefore consists of the
zero-iteration exit, the first normal exit if reachable, and the violation
from the first or second execution if either fails. This bound follows from
the operation semantics and does not apply to bodies with moves, toggles,
conditional writes, or observation renewal.

After exact alias substitution, the builder can determine the second
iteration's result on first success without rerunning the body. A check
preceded by a write to its region sees the same constant in both passes.
An entry-dependent check on an unwritten region also sees the same value.
The first entry-dependent check whose region ends vacant is exactly the
second iteration's failure; if none exists, the second iteration succeeds.
The published closure therefore adds one optional diagnostic region to a
borrowed immutable body. Building it takes a scan of the specialized
fragment and temporary storage proportional to its written footprint and
entry checks. Applying it evaluates the body once, without a state-vector
copy. The Zig oracle still compares 4,096 bodies, two alias partitions and
every input state against direct repeated execution.

The cached diagnostic assumes exact alias coordinates and must be
recomputed when further substitution changes aliasing. The closure exposes
its positive exit and reachable violation. It still needs to be wired into
a graph node that feeds both zero- and positive-iteration exits to an
arbitrary continuation.

The continuation experiment now evaluates both loop exits with a shared
immutable entry and a sparse write overlay. The zero-iteration path
visits the continuation directly. A successful body feeds its positive
exit into the same continuation even if a later iteration can fail.
The visitor sees each reachable violation and can aggregate normal
outputs. A test with 8,192 input regions exercises a loop and continuation
that together retain only two overlay entries. This measures overlay
size, not elapsed time. The experiment composes one specialized loop with
a straight-line continuation; arbitrary nested choices and compact
publication of their outputs are separate problems.

## Shared control tails

An immutable array of control nodes now connects linear effects, choices
and specialized loop closures by 32-bit successor IDs. A loop's zero and
positive exits target the same successor. A branch borrows its parent's
sparse overlay and records only its own writes, so evaluating another
branch cannot observe the first branch's changes. The test publishes two
correlated writes as one outcome through nested choices, alongside the
unchanged outcome. The loop test uses the same graph interpreter.

Control sharing bounds the representation of common tails. Interpretation
still enumerates paths and each overlay read may search its parent chain.
This establishes a compact graph representation for the experiment,
without claiming that evaluating arbitrary branching graphs is cheap.

Choice is set union on observable outcomes, so a builder can fold identical
successor IDs and intern unordered pairs of successor IDs. This is safe
for unguarded choice with no branch-specific effect on the edge. It
preserves the set of normal and violation outcomes, not path count.
After 10,000 repeated unions with the same pair in reverse order, the
test retains three control nodes and visits two terminal outcomes.
The hash index is builder data. The graph only needs the nodes.
This is structural sharing; distinct subgraphs with overlapping outcome
sets can still force repeated visits.

Guard edges select a successor from the current occupancy of a region.
The sparse interpreter follows only the matching successor. Testing an
unchanged region again sees the same fact, including when two symbolic
operands have been mapped to the same exact region. The test enumerates
all entry occupancies under both identified and separate guards and
checks the precise failure condition. This models deterministic
predicates over concrete entry states; symbolic guards will also need
to carry facts about their path into later queries.

Symbolic input evaluation now refines an unknown occupancy only on
observation. Guard successors inherit their respective input facts.
Writes shadow those facts for subsequent reads, while the facts still
describe the original input. A check on unknown occupancy reports a
possible violation and continues on the occupied refinement. The test
observes one symbolic region at index 8,000 and verifies that a repeated
guard cannot introduce an inconsistent path, while an unguarded check
reports a failure and still has a normal exit. Unknown occupancy is
distinct from unresolved aliasing: this evaluator still requires exact
region coordinates and reports reachable diagnostics without publishing
their complete path conditions.

Violation visitors now receive the path overlay, including a vacant
entry refinement for a failed check of an unknown region. Normal
continuation receives the occupied refinement. The overlay separates
entry facts from writes, so a diagnostic can still query the guard's
original input after that location is overwritten. The view is
borrowed for the duration of the visit. The graph still needs a
persistent sparse representation of the outcome conditions to reuse
them across separate evaluations.

For comparison with the shared graph, an owned outcome table now records
sparse input predicates and either a violation or the final writes. The
collector takes the latest write for each region across all overlay layers.
It can replay concrete inputs after discarding the construction overlays.
The test compares the table with direct control-graph interpretation for
all entries of a two-region graph. Publication assumes exact alias
coordinates and replay assumes a concrete entry over the relevant
locations. The table materializes one clause per visited outcome and can
grow exponentially; its role is to expose the semantic interface and
provide a comparison point for a shared representation.

## Semantic Graph input

The real relocation implementation in the Virtual fixture now supplies
the first compiler-derived effect graph input. Operand extraction is shared
with the earlier observation-store experiment. The graph expresses the
occupancy projection as source and destination requirements followed by
two updates. Identifying both operands makes those requirements
incompatible, so either initial state fails before any update. The test
checks this as well as a successful move between distinct regions.

This path analyzes the implementation body and validates its occupancy
effects. It does not interpret Virtual dispatch or claim authority,
generation retirement, or full move safety. Those effects must be
represented explicitly before this projection can replace an existing
safety proof.

Relocation now also marks the source's entry observations retired.
Occupancy is a last-writer property; retirement is accumulated by union
within a segment and preserved by the sparse interpreter and publication.
Thus a later write can restore occupancy without reviving an observation.
The same compiled relocation body, stitched twice with opposite mappings,
restores entry occupancy while retiring snapshots from both regions.
This is a projection for observations already present at entry.
Snapshots created between moves still need their own identities and
validity rules. Authority is also outside this projection.

The compiled move now checks write authority on both operands before
changing occupancy or retiring entry observations. These obligations
are ordered segments and are remapped by stitching. The caller supplies
exact per-region permission; the fixture independently denies the source
and the destination and checks that both failures leave storage and
observations unchanged. Permissions are immutable for this fragment.
Loan acquisition, completion and symbolic permission conditions in
published outcome clauses still require representation.

Published outcome predicates now distinguish occupancy and write authority
by property as well as region. An unresolved authority check refines the
denied and granted alternatives and retains their distinct conditions.
Replaying the published summary matches those predicates against the
caller's occupancy and authority. The test compares direct evaluation and
replay across all relevant concrete assignments, including denial before
any write or retirement. These facts still describe immutable entry
authority; they do not model executions that acquire or return it.

Ordinary direct calls within the relocation fragment now lower through
the same stitch operation used by the experiments. The compiled Virtual
implementation calls a helper with reversed formal order. The caller's
substitution derives from the semantic argument fields and their binding
identities; the experimental test supplies no mapping for that internal
call. The helper is inferred in its own coordinates before stitching.
Only direct calls with resolved, effect-free binding arguments and the
existing two-region interface are handled. The cache owns one immutable
summary per function in the Semantic Graph. A pending entry detects
recursive inference and is removed on failure. Completed summaries keep
stable addresses as the index grows. The fixture checks that a second
query reuses the same summary and that the caller and callee each occupy
one cache entry. A cached caller now keeps an immutable reference to the callee plus
the two-entry substitution. Publishing the caller therefore takes
space proportional to its own operations and call sites. The fixture
checks that the caller stores one call edge and the callee stores one
move. When requested, stitching follows call edges and composes their
coordinate maps before reducing the instantiated checked writes. This
still traverses expanded call paths during materialization. A shared
evaluator or a bounded summary for interacting effects is needed to
avoid that work.

The compiled caller of a Virtual method now projects the registry's
unconditional relocation declaration through the same operation builder
as the concrete relocation primitive. It resolves source and destination
from the semantic input positions. The fixture verifies the resulting
occupancy and retirement, with only the caller in the inference cache.
No implementation body is needed for this projection.

The result describes the declared move, not the entire Virtual call:
receiver validity, captured dependencies, latent access and early
termination still need modelling. The production checker verifies
contract conformance before the test inspects the graph.

## Evaluation by local entry state

A query cache for the two-port graph keys results by summary identity,
entry occupancy, immutable write permission and exact alias pattern.
It stores the resulting occupancy, a retirement delta and the first
failure. Call edges map those outcomes back to the caller's coordinates,
including mutations that precede failure. The two-port fragment admits
16 separated entries and four aliased entries. A successful synthetic
graph with 24 levels of doubled calls uses one cached evaluation per
summary, 25 in total, instead of expanding 2^25 move steps. Small graphs
are checked against the established checked-write interpreter for every
entry. These are counts, without wall-clock or memory measurements.

The materializer and cached evaluator now share one elementary move
definition. Both consume its ordered authority, occupancy and update
steps. A second call that fails retains the first call's writes and
snapshot retirement. The experiment relies on the small interface.
Generalizing it by including
all signature properties in the key would recreate the state product.
The useful design question is which input facts an interacting component
actually consults, and what representation can share the remaining cases.

Each cached outcome now records the entry facts actually read along its
execution. Call edges map those dependencies back to the caller.
An occupancy read dominated by a caller write does not become an entry
dependency. Replay uses cached values only for written ports and keeps
the current caller's values for untouched ports. Alias shape remains a
required part of the match. A test varies two occupancies and destination
authority after an early source denial and checks that all eight inputs
share one cached row while retaining their respective occupancy.

This prototype scans the rows of a summary. There can be at most 20
different concrete entries for the two-port domain. A wider interface
needs indexed matching and a bound on the number of interacting
observations; the projection rule by itself gives neither.

## Variable-width call boundaries

Compiled relocation summaries now derive their writable-reference ports
from the signature, with no fixed port count. Each elementary relocation
still connects two ports. A direct call stores a substitution only for
the callee's writable-reference interface. Nested substitutions compose
before materialization. A compiled four-region wrapper exercises two
calls to a shared helper on independent pairs and verifies both outputs
and both retirements.

The existing production checker rejected the alternative fixture that
used a single intermediate reference as both a destination and a source
across successive helper calls. This experiment uses independent pairs
to exercise variable-width boundaries; it does not resolve that
production limitation. The cached evaluator remains a two-port
experiment, separate from variable-width materialization.

The compiled four-region wrapper now runs through a mixed evaluator.
Wide summaries traverse their local operations and map call boundaries.
Two-port subgraphs with only two-port descendants reuse the demand
cache. Both independent helper calls in the fixture use the same local
entry and therefore one cached outcome. The aliasing test then identifies
the second helper's ports and compares the failure and the already
completed first move with materialized evaluation. The cache currently
selects components by summary width and call structure. Discovering
components inside a wide body and bounding work across wide calls
remain open.

Summary publication now projects away unused writable formals. The
boundary retains signature order for surviving ports and remaps both
local moves and deferred call substitutions. Because callees already
publish projected boundaries, this also removes unused ports across
ordinary call edges. The compiled wrapper takes five writable inputs
but publishes four ports, with the unused input placed first to
exercise remapping. This projection describes the relocation fragment,
including the supported contract projection; it is not a claim that an
unmodelled effect cannot access a removed parameter.

## Shared operation and use arrays

The new compositional graph core shares immutable blocks. Each operation
names its input and result values, each value indexes its producer and
first consumer link, and each indexed boundary entry identifies an
input and output value by property. Composition stores cross-block
links and bypass decisions in an overlay. A changed input seeds a
worklist, which follows consumers and propagates through proved checks.
An overwrite ends that propagation. A contradictory check stays
observable and is never bypassed.

The scaling test connects blocks with 4,097 and 4,100 operations and
one common property. It probes 4,097 boundary keys, records one new
cross-block link, visits one producer and three consumer nodes, and
visits three consumer links. It bypasses two checks. No interior
operations are copied. The exhaustive test compares 128 short sequences
and checks that reduction preserves the first failing check and the
value up to that point.

This version takes already-instantiated exact property keys. It uses
the existing operation order for control reachability. It needs
explicit control edges before it can share arbitrary nested branches,
and alias-sensitive operands need certificates or conservative
dependencies before the same composition can cross a non-injective
substitution. The pairwise overlay is a starting point for nested
composition; it does not yet publish the next indexed boundary.
The relocation-specific alias worklist was superseded by this generic
producer-consumer experiment before publication.

The composition now keeps a property-indexed boundary across appends.
For each property it retains the first external input and current output.
Each appended block gets an instance coordinate, so many instances
share arrays without sharing their connections or rewrite decisions.
The builder stages seam discovery before publishing the links, bypass
entries and boundary updates. Each append probes and updates only the
incoming boundary and follows its affected consumers. The probe counter
counts discovery lookups; boundary publication makes a second pass.

A test appends the same one-check block 1,000 times. Each append consults
one property and visits two nodes and two links, independently of prior
depth. The shared consumer still has a single operation in memory. The
instance and bypass metadata do grow per append. Composing two already
assembled compositions without splicing their instance metadata remains
open, as do branching control and alias-dependent rewrites.

Copy operations now consume one property's value and produce another's.
The same indexed worklist follows all consumers of the changed value.
A discovered constant can therefore cross properties and a later
block boundary. An input port used only for reading leaves the existing
output coordinate intact. A focused test makes one changed port feed
two copies, bypasses a check on one copy in the current block, and
bypasses another on the other copy when the next block is appended.
The copy rule models property flow. Resource moves still require
multiple linked updates, custody and temporal obligations.

Potentially failing checks now have a separate indexed control chain.
The first check in an appended block links to the accumulated final
check, even when their data properties are disjoint. Total writes and
copies do not acquire a global control link. Their values are observable
on normal continuation through the relevant checks. Bypassed checks
remain no-ops in the control chain, so a data reduction does not discard
the predecessor order. The test composes disjoint properties and checks
that it creates one control seam and zero data seams. This models
straight-line normal continuation; branches and control join are still
outside the core.

Deferred region substitution now remaps property keys at the boundary.
An injective mapping can expose seams while sharing the existing indexed
interior. Before processing the worklist, composition detects collisions
between instantiated keys. The test uses a write and check through
different symbolic ports: identifying them would make it unsound to
fold the check using the caller's entry value. The builder rejects that
case without committing any links or rewrite decisions. With distinct
mapped keys it folds the check after visiting the producer and consumer.

This is a fail-closed fast path. Unknown overlap still needs a caller
proof or conservative dependency representation. The next comparison
is whether rebuilding only the collided use chains can recover
the exact semantics while retaining unchanged interiors.

Exact alias collisions now have a replay baseline. Values retain their
property index, so the builder can re-emit operations in original order
under the merged coordinates using the same operation and use arrays.
In the counterexample, the check is connected to the preceding write
from what was originally a separate port, and its failure is retained.
The test records two rebuilt operations for the collision and zero for
the separated path. Replay cost is linear in the incoming interior and
is counted separately from seam visits. This is a correctness baseline
for comparing a future repair of only the affected use chains.

Each value now also links to the previous definition of its property.
Walking that chain plus consumer links indexes all direct alias
incidence, including copies that read one property and define another.
A scaling test merges two ports and finds four incident operations out
of 4,101. A check on a copy's output is outside the seed set; it may
still be affected transitively. Exact specialization currently reports
both the incidence count and the full replay count. This separates
the size of the initial repair from the cost of the correctness
baseline, without assuming that repair stops at the initial seeds.

Exact alias specialization now replaces full replay with operand patches
on shared operation arrays. It constructs the merged boundary and
visits the indexed incidence in execution order, tracking the current
definition of each merged property. At scale it touches four of
4,101 operation nodes and copies no operation arrays. It still scans
the boundary to group ports. Reverse links and cached copy facts are
in original coordinates, so the reducer conservatively skips fact
propagation into repaired instances and does not use their cached
copy facts to reduce subsequent blocks. A regression checks that an
invalidated copy fact cannot bypass a check across the next seam.
Rebuilding affected reverse links and propagating through them would
recover precision while retaining the shared interiors.

Repair now builds a temporary reverse-use delta as it redirects operands.
The worklist skips displaced consumers on the immutable lists and follows
new consumers through this delta. An entry fact can therefore cross the
repaired instance and become a valid copy fact at its exit. The new
test propagates through a check and a copy whose operand changes
under aliasing, then folds a check in a third block. Static copy facts
from the unspecialized block remain unavailable in repaired instances
unless propagation has re-established them. The reverse delta currently
lasts only for the append; recomposing a published composite with
changed inputs will require retaining or rebuilding its reverse index.

Reverse-use patches now survive publication along with a reverse index
for inter-instance seams. Given a fixed entry fact, specialization
starts at the assembled frontier and follows both kinds of links.
It publishes conditional bypass decisions in a separate overlay,
leaving the base graph reusable. The test visits three operations
and four links when the entry fact satisfies the first check. With
the opposite fact, propagation stops after one operation and one
link. This provides a traversal across assembled interiors; stitching
two published composites with shared instance namespaces remains open.

A stitched pair now borrows two assembled compositions and scopes their
coordinates by side. Its frontier is a view over the two indexes.
It records only the links at the intersection and the new bypass
decisions from the affected right-side uses. The scaling test joins
4,097 left instances with 4,098 right instances. It probes two boundary
entries, visits three operation nodes and four data links, and adds
one control seam. Both interiors remain shared. This pair view is not
yet a recursively composable summary type; deeper composition needs a
coordinate scheme that keeps boundary and seam resolution bounded.

Published stitches can now be reused as operands of another stitch.
Each child occupies an instance range, so two references to the same
child have distinct coordinates without copying its instances.
The parent indexes the union of boundary ports and only its own seam
links, facts and bypasses. Propagation resolves a value by descending
the instance ranges and checking indexed reverse seams on that route.
Control keeps indexed first and last checks and adds one edge between
the child control chains.

The scaling test still shares both large interiors and now stitches the
result with itself, checking the shifted coordinates and control edge.
The published boundary is rebuilt at each stitch, and resolving a
visited coordinate takes time proportional to tree depth. Neither cost
is captured by the semantic node counter. A skewed tree can therefore
still be expensive despite sparse node visits.

An independent sequential interpreter now validates assembled graphs
through their published coordinates. It follows forward seam links
and repaired operands, accounts for bypasses in each enclosing stitch,
and takes the first failing check in execution order. The nested test
uses the same copy-and-check graph twice and checks both input values
against the direct predicate, including the first instance's diagnostic
coordinate and the final output of the second instance on success.
The interpreter deliberately traverses the interior and serves as a
correctness oracle for the sparse composition algorithm.

Published ports now carry the known value of their output, conditional
on normal return. A new seam reads this fact directly from the source
frontier. Boundary publication also picks up facts discovered in the
current stitch. The counters distinguish boundary probes, boundary
entries copied into the published index, and tree routing hops while
following affected values. Wrapping a source in 128 stitches with empty
siblings does not add routing hops when that source is stitched to a
fresh reader. The test visits one reader operation and takes two hops,
both on the destination side. A deep destination can still incur
routing proportional to depth.

## Physical reduction at publication

Publication now returns a shared operand directly for identity, or when
the right operand is a total constant overwrite whose outputs already
hold on normal return from the left. The certificate is computed while
building blocks and cached on stitches. This drops the entire right
instance and adds no bypass, seam or frontier allocation. The rule
assumes exact region coordinates. It does not apply to a renaming that
can merge regions, to observable writes, or to operations carrying
obligations or other effects.

A ReleaseSafe run of the focused overwrite test measured 10,000
publications at 1.80 ms with zero allocations and a single retained
instance. For comparison, 10,000 independent unreduced stitches of the
same inputs, each released before the next, took 164.26 ms, used
50,000 allocations and requested 13,040,000 bytes cumulatively.
Each unreduced result retained 1,160 bytes before deallocation,
excluding its borrowed inputs. The difference between cumulative
allocation and retained bytes was 144 bytes per stitch, not a peak
scratch measurement. These are small synthetic measurements with a
counting test allocator; they do not represent compiler build speed.

The retired prototype was measured with:
`zig test -O ReleaseSafe src/4_semantics/safety/compositional_graph.zig --test-filter 'physically drops'`

The publication rule also removes a certified suffix of pure checks.
Such a suffix leaves state unchanged on success and requires the
conjunction of its per-property conditions. Contradictory conditions
invalidate the certificate within a block and across seams. An
alias-repaired instance does not currently reuse this certificate.
The test publishes a previously proved check 10,000 times with no
allocations and verifies that a contradictory suffix remains present
and reports its first failure. Mixed writes, checks and copies still
use the graph and its ordinary reduction rules.

## Persistent frontier index

Published stitches now use a compressed binary radix tree keyed by the
34 bits of region and property kind. A stitch shares the left root when
it is already published and copies only the paths updated by incoming
ports. Lookup depth is bounded by the key width, independent of stitch
depth. The right ports still require a scan because their instance
coordinates shift. Published trees borrow subtrees from their left
operand; the operand must outlive the result.

The new test changes one port in a 4,096-port frontier. It updates one
boundary entry, creates 13 index nodes, and verifies that the untouched
root child is shared and the old frontier still has its original value.
Initial conversion from an assembled hash frontier still inserts each
port separately. The arena also retains intermediate paths when a
single stitch inserts many ports, so initial and wide publication need
a bulk builder before drawing memory conclusions. Routing inside a
destination graph is a different cost and still depends on stitch depth.

Frontier publication now sorts an incoming hash boundary once and
merges a sorted batch into the persistent radix tree. Already
published boundaries are traversed in key order. The merge visits
changed prefixes once and allocates a node only for the final tree.
It shares untouched subtrees and uses inline scratch for small
batches. For 4,096 distinct ports, initial publication allocates
exactly 8,191 nodes, the size of the final binary radix tree. A
subsequent change to one port still creates 13 nodes and leaves the
original frontier intact. Wide right operands still require one pass
over their ports and temporary storage proportional to boundary width.

## Compiled effects in the common graph

The compiled relocation fixture now exercises the shared def-use graph.
The adapter reuses the established relocation operation definition and
lowers its authority, occupancy and entry-observation effects to ordinary
checks and updates. It takes argument substitutions from the inferred
Semantic Graph summary. Two calls in the four-region function share a
single operation block. The test verifies both moves and retirements,
then denies destination authority and verifies that the graph has no
normal exit to publish.

The adapter covers a straight-line relocation body or calls to
straight-line leaves. It leaves nested compiled substitutions, captured
authority, generation renewal and arbitrary control to future graph
lowering. It uses the original relocation inference as input, rather than
replacing the production checker.

Compiled relocation lowering now follows nested direct calls under
composed substitutions. It publishes each distinct function plus
exact mapping once, and shares one elementary move block across all
instantiated moves. An identity forwarding wrapper reuses the child
graph directly. The compiled four-region fixture now enters through
that wrapper and verifies the two moves, two retired observations,
and the denied-authority case. The adapter has a compilation arena
and distinct cache entries for distinct exact mappings; it does not
yet bound the number of such mappings or infer recursive summaries.

Generation values now use the same def-use and seam representation as
Boolean properties. A fresh generation is identified by its operation
instance and local value coordinate. Copying that value captures the
generation, while later renewal of the original property produces
a distinct token even when the renewal block is shared. Fresh operations
are excluded from the constant-overwrite certificate, so publication
cannot discard a renewal as a redundant Boolean update.

The test captures a snapshot between two uses of the same renewal block
and verifies distinct generation identities after composition. This
models symbolic token flow in straight-line graphs. A validity check
must still relate a snapshot to its region's current generation, and
loop analysis will need a finite abstraction of such identities.

Generation validity now uses a two-operand equality obligation in
the common graph. Both operand links carry their slot, so an exact
alias repair can redirect either independently. Equality is a
potentially failing operation on the existing control chain.
The interpreter accepts a snapshot against the generation it
captured and rejects the same snapshot after renewal. A separate
test verifies repair of the second operand when two generation
ports identify the same storage. Reduction currently leaves these
obligations in the graph; it does not yet infer symbolic equalities
or abstract generations at loop headers.

## Finite equality for generation loops

For the deterministic generation-only fragment, a loop boundary can
retain the equality partition of its live tokens. Fresh operations
produce tokens distinct from all boundary tokens. Copies preserve
identity and checks only compare it. These operations are invariant
under bijective renaming, so a canonical first-occurrence numbering
represents all concrete states in a partition. The closure repeatedly
applies the same graph interpreter until a boundary partition repeats
or an obligation fails. A repeated partition covers all later steps
in this deterministic fragment. The number of partitions is finite
for a fixed interface but grows quickly with its width.

The test checks two cases. Keeping the original snapshot reports a
failure on the second iteration. Reacquiring it on each iteration
stabilizes after one transfer, although concrete generations keep
changing. The algorithm exposes a finite oracle for this fragment.
It does not yet factor independent ports, express custody of historical
values, or compose nondeterministic loop summaries.

Generation closure now uses a worklist of whole boundary partitions
and a set of reachable failures. Each unguarded alternative is a
shared graph with its own sparse footprint; omitted ports pass through.
The loop stops when every reachable partition has been processed under
every arm. The test renews a generation in either of two arms, each
refreshing a different snapshot. It retains exactly the two correlated
positive outcomes and the zero-iteration entry. Separate read arms
report the two reachable stale-observation failures. This remains an
explicit finite oracle. Guarded alternatives, independence across
larger interfaces and publishing a reusable loop transformer remain
open.

Loop closure now anchors the distinct entry generations. Later states
may keep a named entry token or introduce a fresh equivalence class.
Only unnamed classes are renumbered when a state returns to the loop
boundary. This distinguishes the zero-iteration output from a
refreshed output even when both have the same internal equalities.
The refreshed loop reaches two normalized states and then stabilizes.
In the alternative-arm test, five anchored states refine the three
unanchored partitions. This is the information another summary would
need to compare the loop output against a caller's retained input
snapshot. A reusable loop node still needs to instantiate the
anchored classes and their fresh counterparts into the caller.

Anchored loop outcomes can now supply generation inputs to a continuation.
Instantiation checks the entry equality partition, maps anchored classes
back to the caller's tokens, and assigns fresh classes a loop invocation
namespace. Distinct invocations must use distinct IDs. The test compares
the post-loop generation with a caller snapshot: zero iterations preserve
the snapshot, and a positive renewal makes the check fail. A second
invocation also produces a distinct fresh token. This exercises the
boundary substitution directly. It still enumerates reachable outcomes
for a given entry partition, and invocation IDs are supplied by the
test rather than allocated by a published loop node.

Loop continuation evaluation now checks its generation interface and
allocates invocation identities through a shared namespace. It reports
failures from the loop itself and evaluates the continuation on every
correlated normal exit. Each continuation evaluation also gets its own
fresh-definition scope so its local graph coordinates cannot collide
with generations retained from elsewhere. The test observes one normal
exit and two failures, one inside the loop and one in the continuation.
This is composition for a previously closed entry partition. It still
enumerates its normal exits and has no compiler lowering for loop nodes.

The closure now owns its ordered port interface. Continuation application
cannot reinterpret the same positional rows using a reordered port list.
It validates and binds entry generations once before emitting diagnostics
or allocating invocation IDs, then instantiates each output in one pass.
A regression rejects a mismatched entry partition without consuming an
invocation ID. Normalization during fixed-point discovery still scans
live tokens, and continuation evaluation still enumerates output rows.

Generation normalization now indexes unnamed tokens by identity and
assigns class labels in first-occurrence order. This replaces pairwise
comparison with expected linear work per boundary. The fixed-point
solver reuses the index capacity between transfers. A 4,096-port test
normalizes distinct inputs and then a mix of retained anchors and
shared fresh classes without any further allocations. This improves
the cost per state. It does not reduce the number of reachable states.

Generation loop alternatives can now be guarded by equality or inequality
of two entry ports. The condition is evaluated on each reachable
partition, before the arm executes. A disabled arm contributes neither
normal exits nor violations. Guarding both snapshot reads by their
validity preserves all five correlated states and removes both stale
read diagnostics. Negating one guard recovers only that arm's diagnostic.
These are boundary guards for the finite oracle. Lowering nested control
from the Semantic Graph still requires shared control and value joins.

For the loop model where each iteration chooses one atomic arm,
the component experiment groups each arm's entire footprint with
its guard operands and merges ports sharing an entry token. Disjoint
components can interleave because each arm acts on only one component.
Fresh generations cannot introduce equality between components.
The test discovers 64 independent renewal components and then verifies
that an equality guard and a shared entry token merge four of them.
The discovery experiment currently probes every port for each arm.
The existing closure still enumerates joint rows; the component
partition is the input needed to replace that enumeration.

The generation oracle can now close independent components separately
and retain their projected rows as an implicit Cartesian product. Each
arm is assigned to its component and diagnostics retain the original
arm IDs. Entry labels are shared anchors; anonymous labels are local
to a factor. A two-port test compares the product against all four
joint outcomes. With 64 independent renewal arms the factored result
stores 128 labels for 2^64 combinations, without enumerating them.

The solver still uses full-width temporary rows while closing each
factor, and component discovery probes the frontier for each arm.
Continuation application still consumes joint rows. Sparse local
scratch and composition of factored results remain open.

Joint and factored closures now share one fixed-point solver with
runtime-width rows. A factor supplies only its own ports and remaps
its guard operands to those columns. Its interpreter scratch, saved
rows and per-arm boundary bindings are sized to that component,
even when the surrounding interface is wide. Entry labels retain
global anchor numbering. The joint oracle still uses the same solver
over the full interface, so its semantics cannot drift from the
factored path. Component discovery and assignment still scan global
ports and arms; this change bounds solver storage, not discovery cost.

Component discovery now visits each arm's published footprint and
looks up columns in an index of the loop interface. The factor
builder groups arm IDs and column IDs in two linear passes, with
indexed lists that preserve source order. Closing a factor no longer
scans all global ports and arms to find its members. The solver
still builds per-arm bindings against the local width and can
enumerate many states within a connected component.

Factored results now answer a generation equality obligation directly.
An index maps each boundary port to its factor and local column.
Cross-factor comparisons need no rows because the partition includes
shared entry identities, and fresh tokens cannot bridge factors. A
comparison within one factor checks its correlated rows and stops
as soon as both outcomes are witnessed. Tests exercise a condition
that can pass or fail within one factor and a cross-factor condition
that needs zero row visits across 64 independent components. This
supports equality obligations; applying arbitrary continuations still
requires a dependency-aware relational transfer.

An equality obligation now transfers the factored normal relation.
It compacts only the relevant factor's surviving rows, reports a
reachable violation if it removed any rows, and leaves previously
collected loop diagnostics intact. A definitely false cross-factor
check empties the normal relation without looking at rows. Tests
verify that a repeated check does not report a second failure after
a successful refinement, and that no check is reached after normal
continuation becomes empty. Filtering retains the original row
allocation for the lifetime of the mutable result.

A generation copy can update correlated columns within one factor.
Refreshing a snapshot after a preceding check retains the surviving
correlations, and subsequent equality obligations see the copied
generation. A copy across independent factors explicitly requires a
join and leaves the relation unchanged. This transfer updates rows in
place. It can leave duplicate rows after overwriting the distinguishing
column, so reduction of the resulting factor is still needed before
using this transfer in a fixed point.

Copies within one factor now canonicalize and deduplicate the affected
rows during transfer. Only anchored labels survive renumbering.
The row index refers to already retained prefixes and is reserved
before any mutation, along with scratch for one row. The regression
checks that the refresh collapses duplicate outcomes while preserving
the distinct entry and fresh-generation cases. Storage capacity
remains available for the lifetime of the mutable factor.

Cross-factor copies now join the two factors they connect. The join
retains entry anchors and separates anonymous labels before running
the ordinary copy and compaction. All fallible allocation completes
before the join is committed. A test copies between two of 64
independent factors, checks that their four pairings reduce to two
outputs, and confirms that a third factor remains separate. Only the
two interacting factors are enumerated. The temporary row slab still
has product capacity even when the copy collapses most combinations.

## Symbolic dependencies instead of eager products

The existing generation closure is a finite reference model. A transfer
describes what an operation does to symbolic inputs. A set of abstract
states describes which input combinations are reachable. Give both the
same property keys, token identities and check semantics, while allowing
a transfer to use def-use terms and a state set to use guarded
constraints over those terms.

The first straight-line transfer experiment reuses the common block
operations and publishes changed outputs plus ordered residual checks.
A copy forwards the same term and never joins state tables. Overwriting
an output removes its old dependency unless another output or a residual
check still uses it. Fresh terms remain distinct; checks over the same
term disappear. Sixty-four dependent copies become independent again
after renewal. A comparison with their old source then fails. The terms
currently assume the block's exact region coordinates.

For control flow, retain constraints over the values used by each
branch, with joins sharing untouched bindings. Independence should
follow the connected live constraints after projection, rather than a
permanent union of all properties ever accessed together. Diagnostic
reachability must retain prior checks even if their values no longer
appear at normal exit. A loop transfer must preserve symbolic entry
anchors and close over relevant constraints. A concrete-entry closure
only exercises one slice of that relation. The factored generation
solver remains the oracle for checking these choices.

The experiment still traverses a straight-line block once and does not
yet compose symbolic terms across calls or compute a symbolic fixed
point. Comparing that composition with the oracles is the next test
before introducing a general constraint representation.

Symbolic transfers now compose by simultaneous substitution of the
suffix's inputs with the prefix's outputs. Each composition gives
suffix fresh terms a disjoint range. Ordered checks are reduced after
substitution: equality discharges an obligation, distinctness retains
the failure and cuts off the normal exit, and unresolved checks remain
in order. The test composes renewal, capture and access blocks, and
checks the failure both before and after regrouping composition.
This experiment still clones the prefix output index, preserves
block-local diagnostic ordinals, and uses an increasing fresh extent.
It is an exact-coordinate semantic baseline for integration with
persistent frontiers and live-term projection.

Publication now renumbers fresh terms from the roots of the symbolic
transfer: the ordered obligations and normal outputs. Repeated renewal
of a single region preserves one output and one name across 1,000
compositions. A term referenced by a pending or definitely failing
obligation remains available even when the graph has no normal exit.
The renaming preserves equality; it is not a canonical comparison of
arbitrary transfers, because output iteration order can differ.
The current pass scans the live boundary and checks at publication.

Symbolic composition now derives equality facts on normal continuation
from ordered obligations. The same reducer is used for block inference
and summary composition. A check implied by preceding equalities
disappears, while unresolved checks and the first definite failure
remain in execution order. Facts are keyed by SSA terms, so a renewal
cannot inherit equality proved for an earlier generation. The test
eliminates the transitive check following two input equalities and
retains a check after renewal. The equality index is temporary; the
ordered residual obligations still provide its source for composition.

The straight-line symbolic transfer now computes a loop relation as
the union of powers starting at identity. It stops on an empty normal
relation or when a power matches an earlier one up to a bijection of
live fresh names. Composition respects that bijection, so later
powers add no outcomes. In this fragment every retained unresolved
check merges classes among the fixed entry terms and Boolean constants.
A definite failure ends normal execution. Together with the bounded
output interface and fresh-name projection, this gives a finite orbit,
though not necessarily a small one. The test retains the second-iteration
failure for a stale snapshot and reaches a repeat after one positive
transfer when the loop refreshes the snapshot. Entry equalities remain
symbolic, so the same relation describes equal and unequal entries.
This solver handles one straight-line body and uses linear search over
prior powers. Guarded symbolic joins and factored recurrence remain open.

The symbolic loop worklist now closes a set of path transformers under
every unguarded arm. It uses the same composition and fresh-name
equivalence as a single body and retains terminal rows without
extending them. The correlated-renewal test publishes five symbolic
outcomes, including identity. After any renewal exactly one snapshot
matches the current generation. Adding a read arm exposes a terminal
failure reached across iterations. The worklist still enumerates
distinct symbolic paths up to this equivalence; guarded joins and
independence recovery across paths remain separate work.

The symbolic oracle distinguishes equality guards from safety checks.
An unsatisfied guard disables its arm without reporting a violation
or erasing earlier obligations. Guarding the read arm by the equality
it requires removes the cross-iteration diagnostics, while the
unguarded version still exposes them.

## Unifying symbolic terms and graph values

The common stitch worklist now carries Boolean constants and generation
definitions. A fresh identity is the graph's scoped definition coordinate.
Copies forward that coordinate, and a binary obligation consults both
effective operand slots. When both refer to the same generation, the
worklist records a bypass and forwards the identity. Generation terms
in a borrowed frontier shift with the instance range. This preserves
freshness when the same graph is instantiated twice.

The snapshot test now exercises this reduction directly on graph seams:
the check against the captured generation is bypassed, while a later
renewal leaves the stale check active. No separate symbolic output map
is built for this path. This worklist currently derives only exact facts
available at seams, and bypasses remain metadata. The symbolic path
transfer and generation closure remain reference experiments. The
next shared representation needs live constraint roots and branch
reachability before it can replace their symbolic fixed-point behavior.

Publication now removes a suffix consisting of a single generation
equality check when the prefix establishes both operand identities.
The check must forward its first operand to the same property. The
rule uses the effective operands and the published frontier, so it
does not materialize a bypass or allocate a new instance. The snapshot
regression publishes the proved check 1,000 times with zero allocations,
then verifies that publication retains the same check after renewal.
This rule removes a whole obligation-only suffix. Mixed blocks still
need live-value and diagnostic-root projection.

Exact-coordinate block compaction traces definitions backward from
normal outputs and all potentially failing obligations. It removes
overwritten copies and rebuilds the ordinary operation and use arrays.
In the test, 63 of 64 copies disappear. The remaining copy feeds an
earlier diagnostic whose operands must survive later overwrites.
The symbolic reference transfer agrees before and after compaction.

A compacted block retains the original separation footprint, including
keys removed by compaction. A substitution that merges those keys must
use the original block. The experiment is a linear block pass and
currently compares local diagnostic ordinals separately; incremental
mixed-block reclamation still needs stable diagnostic identities.

Diagnostic origins now have their own local IDs, separate from the
operation array index. Compaction retains them, and interpretation
pairs each origin with its graph instance to report a failure.
The symbolic comparison no longer rewrites the diagnostics to match
after compaction. The concrete test also evaluates both blocks and
reports the same original check under a failing entry. These IDs
remain block-local; lowering from the compiler still needs to attach
semantic source locations to them.

Constant writes and fresh definitions no longer register uses of the
value they overwrite. The separate previous-definition chain still
locates them when exact aliasing requires reconstructing write order.
Alias repair only patches operands that read data. In the 4,097-port
seam experiment this reduces the visit count from four nodes and
four links to three nodes and three links, with the same two discharged
checks. The boundary still records input coordinates for overwrite-only
ports, so pruning seams to such ports remains possible.

Published boundaries now record whether each external input is read.
Both block appends and published stitches omit connections to unused
inputs. Exact alias repair derives the flag from effective reverse uses,
including redirected operands. A regression checks that two overwrites
need no seam or propagation and that a read through a merged port does
connect and reduce. This does not yet remove the unused coordinate
from the frontier index, where it also identifies the property updated
by an overwrite.

Exact block compaction now discovers live definitions by worklist.
It seeds the worklist with output roots and the indexed diagnostic
chain, follows operands backward, and sorts only the retained
operations before rebuilding. There is no full interior scan or
interior-sized temporary bitset. A test reduces 8,192 renewals of
one property to a single definition and zero read links. The pass
still scans the frontier and rebuilds the retained operations. Its
cost grows with that live slice, including any diagnostics that
still depend on overwritten definitions.

## Publication without composition history

An overwrite-only prefix can be discarded when an overwrite-only suffix
covers its whole footprint. This includes fresh generations: in this
fragment the suffix never observes a generation allocated by the prefix.
Publication returns the existing suffix by reference, with no links,
bypasses, allocations, or ownership of the discarded prefix. The test
repeats renewal 10,000 times and retains one instance. This reduction
uses an existing graph certificate and scans only the prefix frontier.
It assumes exact coordinates. A mixed fragment with checks or copies
uses the general path, since an overwritten definition may still
determine a diagnostic or an output.

GPG's blocking rule postpones producer-consumer reduction across a
potential intervening alias. Its dead-update elimination also retains
producers needed by postponed compositions. Argi can apply that idea
by treating unresolved interference as an explicit dependency of the
reduced effect. For the write/check/write example, the check needs a
conditional operand selected by overlap. It does not need the entire
original call tree. [Gharat, Khedker and Mycroft, sections 4.6 and 5.1](https://pritammg.github.io/toplas-2020.pdf)

Conditional micro-transformers pair compact effects with conditions
over the input and compose through substitution. The useful analogue
for Argi is to publish normal outputs and reachable violation conditions
over the same symbolic values. Argi still needs its own semantics for
freshness, authority and control, and its own finite abstraction for
fixed points. [Yorsh, Yahav and Chandra](https://gretay.github.io/papers/summaries.pdf)

This experiment does not choose a persistent layout for mixed effects.
Compare independently owned reduced fragments against shared arenas
using retained bytes as well as visited nodes. A useful next test is
retaining a conditional alias operand as a root, then discharging its
condition at a caller without retaining historical layers. A reduction
that relies on separation must either carry that premise in its interface
or preserve the relevant alternative until the premise is known.

The two-port conditional operand experiment publishes an owned value
containing normal outputs and the input to one safety obligation.
The incoming alias partition selects the operand. The source block can
be freed before application. The test reduces 4,098 operations to a
value of at most 64 bytes with no owned heap storage and checks all
consistent Boolean inputs under both exact partitions. A diagnostic
retains its original ID. This is a bounded reference for the alias
counterexample. Enumerating all alias partitions would not scale;
the general representation should share conditions and retain only
interference that changes an observable operand or exit.

The two-port reference effects now compose after both source blocks have
been released. Composition substitutes suffix inputs through the prefix
outputs and physically drops an obligation's operand in a partition
where it is proved. All consistent entries in both partitions agree
with sequential application. Ten thousand repeated overwrite
compositions retain the same by-value summary and allocate nothing.
This reference representation can retain at most one diagnostic.
Composition rejects a second residual obligation instead of dropping
it. General ordered obligation storage and symbolic overlap conditions
that avoid enumerating partitions remain open.

The Boolean reference publisher now also supports variable-width ports
and ordered obligations through a shared decision DAG. Each predicate
compares two instantiated regions of the same property kind. A read
selects the most recent matching write or the entry value. A newer
write through the same formal hides its predecessor under every
substitution for subsequent reads. Earlier obligations retain their
own operand roots. The published graph contains no pointer into the
original block.

A three-port test reduces 4,099 operations to fewer than 12 value
nodes and two ordered obligations, then compares the first violation
or normal output against concrete execution under all five alias
partitions and eight Boolean inputs. Publication does not enumerate
those partitions. This is still a reference builder: each retained
read scans pending writers, and an owned DAG-to-DAG substitution
and live-root reclamation are needed for general composition.

Alias decision DAGs now compose directly on matching ordered interfaces.
The composer visits diagnostic and exit roots, substitutes suffix entry
leaves through the prefix outputs, and interns translated nodes once.
It removes locally proved conditions and retains checks in execution
order. A definite failure cuts off subsequent checks and outputs.
The regression releases both operand summaries before evaluating
the result and compares normal exits and two distinct diagnostic
origins with direct execution. Translation memoizes only reached
terms and bypasses the memo for constants. A regression compares
prefixes with and without over 4,096 terms behind overwritten
outputs. The compositions retain identical ordered obligations and
outputs and make the same number of allocations requesting the same
total bytes. The measurement covers composition, excluding operand
construction. Surviving nodes are still copied, making this an owned
correctness baseline for selective persistent sharing.

Substitution also exposes redundant predicates at the boundary. An
alias select's fallback is reached only when its predicate is false,
so a nested select on the same pair can be bypassed before importing
it. This applies to the symmetric ordering of the pair and needs no
separation assumption. Alternating writes composed 4,096 times keep
four published terms, including the two constants. The regression
checks the aliased and disjoint interpretations after every step.

Publication and composition share a rule for ordered obligations.
The successful continuation of a check fixes the expected value of
its symbolic operand. A later check of that same term can disappear
if it expects the same value. If it expects the opposite value, the
later diagnostic survives and the summary has no normal exits. These
facts are keyed by term identity after substitution, so a write that
changes the operand does not reuse an earlier check of a different
term. Repeating one check 4,096 times retains a single diagnostic.

Successful checks also specialize normal exit values. If an exit
root is identical to a checked term, the exit can use the expected
constant and the diagnostic keeps the original term. Composition
can consume that constant at the seam. A later write through a
potentially aliased port builds a new value and a later check can
still fail with its own diagnostic.

Translation follows reachable terms with a reusable explicit stack.
This bounds native stack use independently of alias decision depth.
A synthetic chain of 32,768 distinct predicates crosses an identity
boundary and preserves its depth and evaluated results. Its pending
work and memo remain proportional to reached terms. This test isolates
translation from the cost of constructing a large write block.

Identity composition can share an already reduced publication in
either order. The result retains the same arrays directly through
one reference count, independent of how many identity boundaries it
crosses. The original allocator must remain live until the last
release. A failing allocator verifies zero composition allocations
and the result is evaluated after releasing both original operands.
Interface validation still compares port coordinates, and this
experiment shares whole identity compositions only.

A publication with no normal exit also absorbs a compatible suffix.
Composition shares the reduced prefix directly, retaining its
ordered diagnostic roots. Allocation accounting confirms that all
suffix storage can be freed while the composed summary remains live,
and a failing allocator verifies that composition reserves no memory.

Alias decision chains now discard repeated predicates even when
other decisions intervene. Traversing the fallback establishes
that each earlier predicate was false, so later tests of those
same unordered pairs can be bypassed before allocating terms.
The importer caches only results computed without these path
assumptions. Distinct roots with shared tails can therefore revisit
nodes, a tradeoff to measure before adopting this representation.
Two interleaved writes repeated across 4,096 compositions retain
the original term count. A concrete storage oracle checks every
alias partition and initial Boolean valuation for three ports.

Direct boundary bindings now memoize by the prefix producer as well
as the suffix input. This is safe because no alias predicate has been
traversed on that path. An instrumented synthetic test binds 256
different input leaves to one 256-decision chain. Translation
visits 257 producer nodes in total, with a separate binding lookup
for each input. A path that crosses decisions before the boundary
still needs context-sensitive translation.

The Boolean publisher and composer have an exhaustive associativity
regression against an independent storage interpreter. It enumerates
all 1,728 three-instruction sequences of writes and requirements on
three ports. Both groupings must agree with direct execution on the
first diagnostic or all output values across all five alias partitions
and eight initial valuations. This covers the currently implemented
Boolean effects and provides a baseline for changing their storage.

Both arms of an alias decision now use term identities. Evaluation
follows either edge in the same indexed graph. The publisher still
emits constant write values, and the importer explicitly requires
that invariant until it can translate both edges under their
respective path assumptions. The exhaustive Boolean oracle covers
the storage change.

Copies now capture an evaluated symbolic source before updating the
destination. The same alias decision graph represents writes of
constants and writes of snapshots. The iterative importer translates
both branches under the corresponding true or false assumptions
and restores the assumptions before visiting sibling paths. A
storage oracle checks initialization, copy and source overwrite for
every three-port alias partition and initial Boolean valuation.

Copy publication can leave temporary source terms allocated when
a later write hides the copy. Context-sensitive translation may
also revisit shared terms under different assumptions. These are
open costs of the general DAG path.

Publication now tracks which interned terms lack incoming edges or
root references. In a finite DAG every unreachable component has
such a term, so an empty set certifies that packing is unnecessary.
Otherwise a topological sweep marks dependencies of exit and
diagnostic roots and rebuilds an exactly sized term array. A
regression with 512 unobserved, overwritten copies retains only the
two reserved constants. The sweep still touches the whole temporary
array when there is dead work, and the head index adds construction
cost even when no sweep is needed.

Packing now discovers terms from the root indexes and traverses
only their edges. The temporary ID map and the ordering pass cover
live terms only. Sorting by original ID preserves dependency order
and adds O(live terms × log(live terms)) work. A focused allocator
test measures the same scratch allocation with one dead term and
16,384 dead terms when the diagnostic root is the only nonconstant
term retained. This measurement excludes construction and release
of the original term array.

Packing now emits each live term after its dependencies using an
explicit stack and a sparse map. Each term has at most two edges, so
the walk has expected linear cost in live terms plus root references.
The exhaustive composition oracle also covers all source and
destination pairs for copies, bringing its inventory to 9,261
programs and 740,880 comparisons across both groupings.

A Boolean copy whose source and destination name the same property
is an identity under every alias substitution. Publication bypasses
it before reading or queuing a write. Adding 4,096 self copies to
a write leaves allocated bytes, term layout and exit roots equal
to publication of the write alone. This only applies to the Boolean
snapshot copy operation, whose semantics have no separate access
obligation.

Publications of check-only blocks certify that successful execution
preserves storage. If the prefix exit vector proves every input
check, composition can share the reduced prefix directly. The
test verifies zero allocations across a write and a nonidentity
check-only summary, and retains an unproved diagnostic on a port
that may or may not alias the write. The fast path currently uses
constant exit roots and certificates from direct block publication.

A check-only suffix with residual obligations can now share the
prefix term pool independently of its interface and root arrays.
On successful composition each prefix exit either remains an exit
or becomes a diagnostic operand, certifying that the entire pool
is still live. The result points directly to that immutable pool
and uses new roots. If the combined checks remove normal reachability,
the ordinary live-root path handles reclamation instead. The regression
retains a prefix write and an alias-dependent suffix diagnostic after
both operands are released. This path copies boundary and diagnostic
arrays and applies only when successful suffix execution preserves
storage.

At a fixed 128-port interface, composition with a residual check
requests the same total bytes for a one-write prefix and for a
127-write prefix with more than 4,096 terms. Separate allocator
accounting verifies that releasing the prefix frees everything
except the shared term array and its reference counter. Releasing
the result frees both allocators' remaining storage. This measures
allocation traffic and retained memory, excluding prefix construction
from composition costs.

Boundary-only suffixes now use one sharing path for checks, writes
and forwards. A suffix root can bind to a prefix exit or a constant
without translating terms. Sharing requires every previous prefix
exit to remain a normal exit or a diagnostic operand. If an old
root disappears or the combined checks remove normal reachability,
composition falls back to root-driven translation and packing. An
authority write now shares an unrelated occupancy decision graph
without visiting its interior. A contrasting case overwrites a live
entry root and verifies that fallback removes the obsolete term.
This certificate is sufficient and can conservatively miss sharing
when an old root survives only as an internal dependency.

Shared term pools now retain their immutable coordinate tables in
the same allocation owner. Boundary composition allocates a new
exit vector and diagnostic list without copying coordinates. Two
summaries with the same coordinate slice can skip the elementwise
interface comparison. The allocation accounting test tracks both
shared arrays and verifies reclamation when the final result is
released.

Published roots now provide a sufficient fixed-point certificate
for deterministic powers. The comparison follows pairs of terms
independently of numbering and checks the ordered diagnostics and
every normal output. In the regression, a check followed by a
potentially aliased write stabilizes between the second and third
powers. Keeping the same values but changing the diagnostic fails
the certificate. Structural comparison can miss semantic equality
and does not provide a general loop closure or a convergence guarantee.

Ordered checks can now use a prior successful check through an
alias decision chain. A selected arm must already establish the
expected value before the proof proceeds through the fallback.
For the stable-power regression this proves the second iteration's
conditional obligation from the first check and the intervening
write. The first and second powers therefore have the same
published effect, including the first diagnostic.

Two further controls distinguish stabilization from recurring
powers. A check followed by a clear through a potentially aliased
port can fail for the first time on its second application. The
second and third powers agree on the tested concrete entries, but
structural comparison does not certify their equivalence. A swap
through temporary storage has period two: its first and third
powers match, while its adjacent powers differ. A closure must
retain both outcomes rather than publish the first repeated power
as the only exit.

Successful obligations now establish alias facts when their two
arms have opposite known values. The proof can use constants and
earlier successful obligations. Later checks and normal exit roots
can use the inferred alias fact, while the originating diagnostic
retains its operand. This certifies equality of the second and
third powers in the delayed-failure regression.

A closure certificate now checks a candidate union of published
effects against the same composer. The union must contain identity,
and appending any body arm to any member must produce an effect
equal to a member. By induction this covers every finite iteration
count. Equality includes ordered diagnostics and normal outputs.
Both the periodic and delayed-failure regressions reject the union
of zero and one step and accept the union that adds two steps.
This verifies candidates without a step limit. It does not construct
them or guarantee that structural equality can recognize all closures.

A two-arm regression checks that closure must be joint. A write
and a read check each stabilize in isolation. Their combined
closure has mixed effects, including a successful check followed
by a write and a diagnostic reached when the write precedes the
check. The certificate rejects the union of the isolated closures
and accepts the six effects obtained by composing the arms.

The Boolean oracle can now discover the joint closure with a
worklist. It keys each composed effect by its first diagnostic
or normal outputs on every consistent entry for a small interface.
There are finitely many keys, so an exhausted worklist guarantees
coverage without a step limit. The two-arm case discovers five
semantic effects where the structural certificate required six
representatives. The reference key grows exponentially with the
interface and is intended for comparison with sparse solvers.

Terminal effects whose reachable checks all report one diagnostic
publish a single unconditional failure. Earlier Boolean terms are
then reclaimed. This brings the structural two-arm closure down
to the same five representatives as the semantic oracle. The
existing two-diagnostic terminal tests still distinguish the first
failure by input.

The Boolean graph also constructs closures directly with a worklist
of reduced effects. It extends each new effect with every arm and
keeps only structurally new publications. For a fixed interface,
import removes a repeated alias predicate on the same path, bounding
decision depth by the finite number of pairs. Leaves are constants
or entry ports. Ordered checks retain at most one requirement per
interned term before a possible terminal check. With a fixed set of
arm diagnostics this yields finitely many structural effects. The
worklist discovers the same five effects as the exhaustive oracle
in the two-arm case and three representatives for the periodic case.
The bound may still be enormous, and the worklist scans known
representatives linearly for each candidate. Generations and control
outside this Boolean fragment need separate validation.

The Boolean worklist now indexes structural effects by their
root hashes. Hashing follows dependency order, using the published
checks and exits and ignoring term numbering. Structural equality
still verifies matching hashes, including collisions. One scratch
array is reused across candidates. Hashing currently visits every
term in the candidate pool, so it remains a cost to measure on
large summaries that share most of their terms.

Term hashes are computed lazily once per shared graph owner.
Subsequent publications over the same graph hash only their root
arrays. Allocation tracking verifies that the second publication
uses the same hash array and that the last graph release frees it.
This trades eight retained bytes per hashed term for reuse. The
prototype's ownership and lazy cache are thread-confined.

One authority property with a clear arm and a check arm has five
closure members both alone and with 1,024 framed occupancy ports.
In a focused Debug run, allocator traffic rose from 6,956 to
417,056 bytes and retained storage from 2,096 to 61,852 bytes.
These are requested allocation bytes, excluding construction of the
arms and including closure indexing and scratch. The experiment
isolates the cost of the dense interface even where extra ports add
no loop behavior. A sparse identity frame would address this cost
more directly than further term hashing changes.

The Boolean prototype can derive a loop interface before publishing
its arms. Every mentioned property stays, as does every port of a
written kind, since an unmentioned port may still alias the write.
Other ports frame through unchanged under the Boolean graph's typed
alias semantics. In the 1,025-port experiment the projected closure
retains one port and has exactly the same allocator traffic and
retained bytes as the one-port baseline. That accounting excludes
the initial projection scan and construction of the arms. An
unmentioned port of the written kind remains in the projection.

Block-level closure now derives the projected interface, publishes
all arms in those coordinates and releases the temporary publications
after inference. A differential test matches it against full-interface
closure with an unrelated authority port between two potentially
aliased occupancy ports. It compares normal values after framing
and the first diagnostic for every consistent Boolean entry.

The exact-coordinate generation oracle now reduces a comparison
known false on every surviving path to a constant contradiction
with the same diagnostic. The stale-snapshot regression retains no
fresh names at failure, while preserving the original diagnostic
under regrouping. This is the generation counterpart of projecting
a proved terminal Boolean effect. Conditional comparisons still
need their snapshots until their outcome is established.

The alias decision graph now represents fresh generation leaves
alongside Boolean constants and entry values. Each import operand
memoizes its own fresh leaf translation, including visits under
different alias assumptions. This preserves sharing within one
instance and gives successive instances distinct names. The
renew-copy-renew test keeps the older name when the properties are
disjoint and observes the second write through both ports when
they alias. Generation comparison and alpha-equivalent closure
remain unsupported in this graph.

Generation equality now uses ordered diagnostic roots in the alias
graph. Identical translated terms discharge the check. Distinct leaf
names, including a fresh name versus an entry name, produce a
constant failure and allow both operands to be reclaimed. A check
whose result depends on aliasing retains both terms. The regression
resolves those terms under aliased and disjoint mappings, and checks
reclamation for a definite failure. The Boolean evaluation and loop
APIs still require a Boolean interface for normal exits.

The same evaluator now handles Boolean and generation values.
Generation leaves are scoped by an invocation supplied by the
caller, which must differ from the namespaces present in the
entry values. A mixed regression checks that occupancy failure
takes precedence over a later generation check, that a stale
snapshot fails with distinct storage, and that both outputs agree
when the ports alias. This evaluator permits concrete comparison
of mixed effects before extending the loop closure.

Structural equality compares fresh names under a single bijection
across checks and exits. Hashes omit name numbers, so equivalent
renumberings reach the exact comparator. The comparator rejects
merging two distinct fresh names or splitting a shared fresh name,
even when some roots point to the same physical pool. This removes
name allocation order from equivalence. A separate bound on the
number of live names in residual obligations is still needed for
general generation closure.

Generation checks with a common top-level alias decision can
reduce to Boolean conditions. If each arm compares identical
terms or provably distinct leaves, the check retains only the
Boolean decision and diagnostic. This also applies when just one
operand depends on the decision. The renew-and-check regression
now publishes the alias predicate instead of historical names for
the failing check. Deeper, differently ordered decisions still
retain their original operands.

The worklist now admits mixed interfaces when generation checks
reduce to Boolean conditions in every reached member. Fresh names
then occur only in exit terms. The finite alias path depth and exit
count bound their number modulo the shared renaming, while Boolean
checks have the previous finite bound. If a binary generation check
survives reduction, the experiment returns an unsupported result
before publishing a closure. A mixed occupancy, renewal and
snapshot loop converges to two members and agrees with four
concrete iterations in both alias configurations.

Residual generation comparisons may survive closure if their
operands depend only on entry names. Identical pairs, including
the reverse operand order, are checked once on a successful
continuation. With finite decision depth and no fresh leaves in
diagnostic roots there are finitely many such pairs. The entry
equality regression retains one obligation, accepts equal input
names and reports the original diagnostic for distinct names.
Fresh-dependent residual checks still stop the experiment.

Generation comparison now walks aligned decision DAGs in
dependency order and memoizes operand pairs. It follows both
arms of the same predicate, or compares a decision with one
leaf. This projects fresh names out of a nested diagnostic when
the leaf comparisons establish its Boolean result. The test
compares against two concrete writes for all five alias partitions.
Unaligned predicates and unresolved leaf equality still fall
back to a binary obligation.

The generation comparison walk now chooses one leading predicate
when the operand decisions differ and advances only the affected
operand. Matching predicates advance both. Each step consumes at
least one decision from the source paths, so the resulting path
length is bounded by the sum of their depths. The concrete
three-port oracle checks both aligned and unaligned cases for all
five alias partitions. The walk can still visit a product of the
source nodes, and unresolved entry equality keeps the binary
obligation.

Residual generation obligations can survive the worklist. Each
successful comparison deduplicates later predicates modulo a local
bijective renaming of fresh names. A fresh name is distinct from
every entry name, so equality inside a comparison depends only on
its local fresh equivalence classes. Diagnostic origins cannot
justify deduplication by themselves. There are finitely many local
patterns because alias decision depth bounds the leaves of each
operand. This bounds the number of retained checks and hence the
total live fresh names across diagnostic and exit roots. Published
effect equality still uses a shared bijection across all roots.

A renew-and-compare loop with a residual obligation converges to
three members. Its repeated effect agrees with four concrete
iterations on the first diagnostic and output identity relations
across five alias partitions and eight entries. Local predicate
deduplication currently scans prior binary obligations.

Residual generation predicates are indexed by the unordered pair
of operand fingerprints. The builder hashes new terms once in
dependency order and checks local alpha equivalence on matching
keys. In the 1,024-obligation regression, distinct pairs require no
exact comparisons and an appended reversed pair requires one
candidate comparison. Fresh names are omitted from the hash, so
fresh-heavy collisions and index memory still need measurement.

A published check can also act as a control guard. Its false edge
disables the arm without a diagnostic. Both outcomes cut off later
checks and exits, and composition preserves which one occurred.
The regression folds a second iteration into the same summary:
if the two ports alias, the first write disables the next arm;
otherwise the later safety check fails. The interface still
represents one guarded arm at a time.

Composition now distributes a suffix over the alternatives in an
inferred closure. It drops unconditional disabled results and
deduplicates structurally equal alternatives. Applying a guarded
exit to the closure of a guarded loop preserves safety failures
from iterations that never reach the exit. The test compares
normal values and diagnostic reachability for all four inputs to
a loop with a Boolean condition and an independent resource.
Conditional disabling remains in the individual effects.

Sequential composition accepts alternatives at both boundaries.
Each valid pair uses the ordinary composer, and disabled pairs
can disappear before publication. In the correlation regression,
each prefix branch stores its guard value, and each successor
guards on the stored value before checking the original condition.
Two of the four pairs disappear. All four entries have exactly one
normal result with the correct correlation and no diagnostic.
The implementation currently tries all pairs and requires a
nonempty successor set.

Alternative composition now rejects a provably disabled successor
from its first guard and a constant boundary value before allocating.
This shortcut applies to prefixes without checks. A prefix with
a reachable diagnostic follows ordinary composition even when the
successor cannot run. A failing allocator validates the allocation-free
case, and a second case verifies that an earlier diagnostic survives.
The alternative iterator still examines the pair interfaces.

Reduced publication now has a frontend-backed comparison for the
relocation fragment. The adapter consumes inferred relocation
summaries, translates each move using the existing elementary
operations, and composes callees in caller coordinates. The
`173_virtual_relocates` fixture compares its four-formal wrapper
against the stitched interpreter for all 4,096 Boolean inputs over
occupancy, authority and observations. Both paths agree on normal
reachability and published state. This adapter uses exact external
coordinates in evaluation and still walks inferred calls when
building a summary. It is an experimental consumer of existing
inference, not a production replacement.

The frontend-backed reduced relocation summary can now be checked
under caller-supplied region bindings without recompilation.
Evaluation snapshots the formal inputs, resolves aliases using the
binding, and commits outputs only on a normal exit. The frontend
fixture tests three noninjective bindings over 512 inputs each
against stitched relocation effects. It compares normal outputs
and checks that a failed evaluation publishes no state.

The relocation adapter assigns distinct diagnostic IDs to the
checks of each instantiated move. Elementary blocks otherwise
reuse local instruction numbers, which would let publication merge
distinct failures. The frontend test selects a failed authority
check in each move, then makes both fail and confirms that the
first diagnostic wins. These IDs distinguish occurrences within
one publication and do not yet map back to source locations.

Allocator accounting around publication of the inferred
`forward_pair` fixture excludes summary inference and evaluation.
In one Debug run the stitched publication requested 12,840 bytes
in seven allocations and retained 12,824 bytes. The reduced
publication requested 23,152 bytes in 114 allocations and retained
1,432 bytes. The retained size is about nine times smaller, while
construction creates substantially more allocation traffic.
The test also checks that both owners release all storage.

ReleaseSafe reproduced the allocation figures. One measured
publication took about 41 microseconds for the stitched path and
231 microseconds for the reduced path, with allocator tracking
enabled. This is a single fixture and timing sample, not a
throughput benchmark.

Reduced relocation construction now uses the first effect as the
accumulator and publishes an identity only for an empty body.
Small call bindings use local scratch, and a terminal prefix cuts
off construction of the remaining body. In the same Debug fixture,
construction fell from 114 to 67 allocations and 23,152 to
15,264 requested bytes. The publication still retains 1,432 bytes.
The frontend differential test covers exact and aliased bindings.

The relocation builder now clears and reuses a single elementary
block across nested calls. Reduced publications own their terms,
so reusing the block does not retain or invalidate earlier effects.
In the same Debug fixture this reduced allocation traffic again,
from 67 allocations and 15,264 bytes to 61 and 13,308 bytes.
Retained storage remains 1,432 bytes.

Inferred relocations now retain the semantic node of each move
and call. Reduced publication retains diagnostic metadata only
for surviving checks. Each entry identifies the move, its nearest
call site and the elementary check. The frontend fixture verifies
that the two failing authority checks refer to distinct call
nodes. The metadata keeps one call site rather than a call trace.

Relocation publication now caches reduced callees during construction.
The key includes the inferred summary, bound coordinates and nearest
call site so reuse keeps diagnostic provenance. The cache is released
before diagnostic metadata is compacted and never enters the published
summary. A synthetic graph of twelve doubling wrappers represents
4,096 calls to a two-move leaf. Construction takes fewer than 1,000
allocations and preserves occupancy and observation retirement.
Distinct bindings or call sites can still require distinct reductions.

Wrapper calls can share a cache entry across distinct incoming
sites when every immediate child installs its own nearest site.
A direct move or a child without a site keeps the incoming
coordinate in the key. With distinct sites in all twelve doubling
wrappers, the focused Debug test requested 307 allocations after
this change, down from 494 with the previous key. The frontend
fixture still distinguishes diagnostics at the two leaf calls.

The doubling regression also measures retained memory after all
construction caches are released. On the Debug host the direct
leaf retained 628 bytes. One, six and twelve wrapper levels each
retained 668 bytes, despite representing 2, 64 and 4,096 leaf
calls. The test asserts the plateau across wrapper depths rather
than pinning byte counts to one allocator or target.

The frontend differential test now also builds a reduced publication
for a relocation inferred from a Virtual call contract. The same
summary agrees with the stitched contract projection for all 64
storage, authority and observation inputs under both a distinct and
an aliased binding. Failure leaves the caller state intact and keeps
the Virtual call node as its diagnostic site. This covers the
declared relocation projection. Other receiver and captured effects
are outside this experiment.

An empty successor set now composes as an unconditional disabled
continuation. Earlier failures still survive, while normal exits
from the prefix disappear. The regression compares this result
with a successor guard known to fail on every normal prefix exit.

## Checker migration

The shared symbolic graph lives in `effect_summary.zig`. Lowering emits
transient instructions from `effect_instruction.zig` directly into its
builder. The standalone stitched graph and its definition-use block
representation have been retired. The relocation differential oracle and
the canonical graph tests still cover aliasing, diagnostics, fresh
generations and physical removal of overwritten terms.

The closure worklist treats an unconditionally disabled path as
the empty relation. It skips those work items and omits them from
the coverage certificate, while retaining reachable diagnostics.
The guarded loop regression verifies closure without a disabled
representative.

Storage relocation now shares one ordered requirement description
between the production primitive and the reduced effect lowering.
Production consumes the occupancy requirements while retaining its
existing access checks, diagnostics and place updates. The reduced
summary consumes the same requirements and the projected updates.
This is the first production consumer of the shared relocation
semantics. The production checker continues to own concrete value
transfer and generation publication.

Reduced publication now consumes a stream of resolved elementary
instructions. A def-use block is one source of such instructions.
The inferred relocation adapter emits the same operations directly,
without constructing temporary definitions, use lists or control
links. The stitched oracle builds its block from that same
instruction sequence. Type validation and ordered diagnostic
interpretation live at the reduced publication boundary.

Relocation inference now visits ordinary lexical blocks and value
sequences through the same ordered traversal as function bodies.
A block result that is also its last statement executes once.
The frontend fixture places the second relocation in a nested
lexical block and verifies that the frontend retains that node.
The reduced and stitched paths still agree on occupancy, authority
and invalidation, including the first failing call site.

Consecutive resolved relocation operations now stream into one
publication. The builder carries the symbolic state through the
sequence, so individual moves require no temporary summary or
second substitution. Calls still compose across summary boundaries.
The stream pulls another instruction only while the normal path
remains reachable, preserving diagnostic order and provenance.

Resolved instructions can now require distinct regions directly.
Publication records a Boolean alias predicate in the same graph as
the other checks. On a successful path it establishes separation
for later reductions. Relocation uses that requirement after the
authority checks. The Virtual frontend fixture distinguishes a
separation failure under caller aliasing from the earlier authority
failure. The stitched reference path retains its occupancy-based
test of the same rejection.

Alias facts on a successful continuation now retain equivalence
classes. Separations are keyed by representatives and reindexed
after a merge. A regression checks separation before merging two
ports and then proves the implied separation of the new class.
A later contradictory check still publishes its own diagnostic.
Merges currently rebuild the sparse separation index.

Generation obligations now establish equality classes on their
successful continuations. The same sparse equivalence mechanism
represents alias classes and generation term classes in separate
namespaces. A proven alias can establish equality of entry
generations. Generation equality never establishes storage aliasing.
The call-boundary test discharges a third equality from two
retained checks and confirms that the composed publication keeps
the original diagnostics.

Alias evidence is indexed by formal region rather than property
ordinal. All properties of a region use the same caller mapping.
A separation requirement over occupancy therefore also constrains
writes and checks of authority on those regions. The regression
proves that this removes a redundant authority obligation both
within a block and across a composition boundary, without losing
the separation or authority diagnostics.

Alias decision fingerprints and structural comparison now use the
same region coordinates as the proof facts. Import and generation
comparison also recognize the same predicate when different
property ports name its regions. The regression publishes the
same separation through occupancy and authority ports, reversing
operand order, and obtains equal fingerprints and summaries.

Published effects can be rebound into a wider caller interface.
The binding preserves property kinds and maps the properties of
each formal region consistently. Extra caller slots observe the
callee's final value if they alias a bound slot of the same kind.
Otherwise their entry value survives. The differential regression
compares rebound and directly lowered copy-and-clear effects over
all three-slot alias partitions and Boolean entries, including
coalescing two formals onto one caller coordinate. This
implementation traverses the published term array during rebinding
and builds extra exits by scanning bound outputs.

Inferred relocations now compile each function in its own interface.
The construction cache is indexed by the inferred callee alone.
A call binds the reduced publication to caller coordinates, keeping
an existing nearest call site and filling it only for diagnostics
that lack one. An identity binding can share the publication when
it needs no metadata changes. The frontend differential cases cover
wider caller interfaces, aliasing and distinct diagnostic origins.

Call binding and sequential composition now share the root-driven
term importer. Binding can resolve a predicate immediately when
two ports become the same caller region, and a terminal obligation
cuts off translation before normal exits are visited. Binding a
one-node or a 4,096-node unreachable exit requests the same bytes
and publishes the same diagnostic. Normal bindings still enumerate
the caller exit vector.

The production relocation primitive now consumes the shared
separation and update steps as well as occupancy requirements.
The update order publishes the destination before retiring the
source, preserving the existing concrete transfer order and
generation refresh. Primitive access checking remains the
preceding production phase. The reduced summary interprets the
same ordered steps on symbolic properties.

Bound composition can now substitute a callee's entries directly
from the caller prefix without publishing a rebound intermediate.
It checks the prefix first and frames additional caller exits
from the prefix state, accounting for writes through aliasing.
The differential regression compares this path with separate
rebinding and composition over all three-port Boolean entries
and alias partitions. The relocation adapter still binds its
diagnostic sites before composing.

Inferred calls now use fused bound composition. A diagnostic
binding supplies the call site only when the importer retains a
callee obligation. Proved checks do not request new provenance
entries, and prefix diagnostics bypass the callee binding. The
frontend tests compare state and diagnostic sites against the
previous relocation path.

The same frontend-to-publication path now covers an unconditional
Virtual invalidation. It lowers into authority and occupancy checks
followed by clearing observation validity. No occupancy transfer is
generated. The test uses the real `apply_edit` wrapper and exhausts
all eight occupancy, authority and observation entries, checking
the Virtual operation site for each failure. This is a projection
of direct input invalidation. Domain effects, conditional outcomes
and mixed contracts remain outside this frontend fragment.

Reduced relocation and Virtual invalidation publications now
renew a generation rather than storing a Boolean observation flag.
The differential adapter projects validity by comparing the exit
generation with its entry snapshot. The Virtual frontend test
also applies the same publication twice with distinct invocation
namespaces and verifies that each application renews the generation.
The stitched interpreter still evaluates Boolean observation validity
as an independent reference model.

The compiled stitched relocation adapter has been removed. The
frontend test retains its full distinct and aliased input matrix
using the concrete storage oracle, and still measures reduced
publication in ReleaseSafe. Relocation instructions now publish
generational effects directly. The old stitched graph experiments
remain isolated from frontend publication.

The separate straight-line SymbolicTransfer publisher and orbit
solver have been retired. EffectSummary owns symbolic publication
and closure. The surviving exact-coordinate block compaction test
still checks the first failure with the independent interpreter.
The repeated renewal regression now exercises EffectSummary and
confirms that 1,000 compositions retain only one fresh term.

Unconditional Virtual input invalidation now lowers every declared
target through the same renewal operation. The two-target frontend
fixture checks all 64 occupancy, authority and observation inputs.
An invalid call publishes no updates. Successful calls preserve
occupancy and produce distinct renewals for distinct storage.

A publication session now reuses reduced function summaries across entry
points in the same Semantic Graph. A direct query and a call reuse the same
callee publication. Call-site diagnostics are bound during composition
without modifying the cached callee. The frontend differential adapter still
compacts diagnostic identifiers for its standalone result.

Concrete relocation now checks typed storage overlap for both the primitive
and outcome guards. Distinct projection identities can denote overlapping
storage, as with C union fields. A future symbolic boundary for projected
operands must represent that relation separately from coordinate equality.

Reduced relocation now emits a storage disjointness predicate. It shares the
symbolic select representation with coordinate equality but has a distinct
predicate key during substitution, reduction, and effect comparison. The
evaluation boundary can query a caller-provided overlap relation without
identifying the two cells or merging their abstract values. The atomic-cell
oracle still interprets overlap as identity.

The reduced evaluator can bind resolved places to the same typed overlap
query as the production checker. A differential test uses one relocation
summary with sibling fields in an ordinary record and in a C union. The
record transfers occupancy, while the union fails the separation obligation
before publishing any exit. Place resolution and interning must precede
application, and this binding does not model writes through unresolved
projections or partially overlapping cells.

The relocation recipe now names one forbidden storage relation. The
concrete transfer, guarded relocation, and symbolic instruction publisher
consume that relation, and both evaluators use the same relation semantics.
An identity test remains available independently for substitutions that
only compare coordinates.

The publication session releases each function's lowered operation buffer
and call mappings as soon as its reduced effect is cached. Later calls use
the retained formal bindings to connect the cached effect. The independent
stitched oracle owns its separate lowering and can still evaluate the
operations for differential tests.

Diagnostic identities are local to each reduced publication. Composition
imports the provenance of surviving checks into the caller's coordinates,
preserving previously bound call sites. Temporary diagnostic metadata is
freed after publication. A repeated-invalidation test checks that 256
operations publish only the two reachable diagnostic sites.

A successful storage separation check now rules out coordinate identity
on the remaining path, so composition can remove a later identity check.
Proven identity conversely implies overlap. Distinct identities alone
leave overlap unresolved. Reversing the two checks in the regression
preserves the first reachable diagnostic under both equality and overlap
without equality.

Production relocation now compiles the shared elementary recipe once per
checker and executes its reduced effect against the entry occupancy and
typed storage relation. The existing access gate supplies authority before
this step. On success, the checker materializes the payload and updates
the production lifetime tracker. The abstract generation values used in
the occupancy interface do not replace tracker identities.

Guarded relocation now executes the same reduced entry checks as a direct
relocation. The result guard can use those checks when a source payload is
available. If the source cannot be materialized, analysis retains the
existing conservative post-state path. Separation is checked before
selecting that path, and destination checks are reached only for an
available source.

EffectSummary can evaluate entry obligations through a demand-driven property
reader. Full execution uses the same check phase before writing exits.
Production relocation supplies occupancy and authority on demand, so its
entry validation no longer constructs an exit vector or fabricates generation
values for properties it does not read.

Relocation publications now carry a custody slot for each region. The move
copies the entry custody token to the destination and clears the source,
independently of renewing the source storage generation. Both transfers
use the ordinary term graph and composition. The token identifies an
opaque caller value; production still materializes that payload and its
lifetime facts through the existing tracker.

Production relocation now queries the destination custody exit after the
shared entry checks. The term identifies which entry place supplies the
destination payload, for both direct and outcome-guarded relocation. The
checker still materializes that payload and performs the ordered lifetime
tracker updates, while avoiding evaluation of unrelated exits.

Summary inference now caches the primitive's normal occupancy and custody
exits projected from its reduced publication. The direct primitive path
and Virtual contract translation use that same projection to populate
their legacy post-state boundary. Availability and storage-generation
materialization at that boundary retain their existing contract semantics.

## Production growth loop comparison

A Debug compiler based on `456aab051` with the local backedge-loan patch ran
`183_dynamic_array_push_through_loop_parameter` with one frontend worker and
the frontend cache disabled. Temporary logging observed the state after
joining the entry with the backedge and running the existing normalization.
The proof and its iteration limit were unchanged.

| Header | Root slots | Symbolic pointees | Symbolic stored values | Opaque stores |
| --- | ---: | ---: | ---: | ---: |
| Entry | 10 | 3 | 0 | 0 |
| First join | 24 | 8 | 4 | 1 |
| Eighth join | 94 | 36 | 25 | 1 |

Every join after the first added ten root slots, four symbolic pointees and
three symbolic values. Lexical places and their storage-generation table each
stayed at five entries. The coverage check therefore fails at table
cardinality before comparing individual facts in this function. The trace
counts slots, including retired identities, and does not establish that the
new pointees or their current observations are equivalent. A loop summary
needs an abstraction for the reachable symbolic storage and payloads, with
generation and custody carried separately, before these tables can stabilize
without discarding live evidence.

The next trace inspected newly retained rows at turns 1 and 7 (zero-based).
Both turns added projections for fields 0, 3 and 1 of the same symbolic
parent (ID 0), followed by another projection for field 0. The stable
partition sequence was 1, 3, 4, 1 in both turns. Parent generations were
23 for the first three rows and 31 for the fourth in turn 1, then 83 and 91
in turn 7. The fields are allocation, shape and length in declaration order.
These rows are generated by the observation key combining parent identity,
parent generation and selector. The embedded storage partition is already
stable. A reduced effect should address embedded values by that stable
storage path and carry the generation snapshot on observations. A
dereference or opaque selector requires referent or domain evidence because
it can retarget. Merging observation identities by partition alone would
discard the distinction needed to reject stale views.

The effect interface now distinguishes a storage generation from a captured
generation of that same region. Both properties carry the same kind of
generation token. Copy captures it, fresh updates the storage property,
and equality checks compare their tokens. Binding both to the same actual
region does not prove token equality. This lets a reduced loop retain a
failure from a later iteration without assigning a new storage coordinate
to each incarnation. The production loop state still needs to supply these
properties for reachable symbolic values and propagate custody separately.

## Cyclic boundaries with dynamic storage

The production flow solver at `686c38825` closes a block by composing each
incoming effect with its successors. Its index proves coverage through
equivalent roots, with limited inclusion for silent guards. The acquisition
loop test closes over two surviving receipts because renaming the fresh
identities preserves their equality relation. This argument applies to a
fixed tuple of visible tokens. An opaque container can retain additional
live resources beyond that tuple.

The boundary of a cycle needs an abstract state with bounded support.
Build the support from the typed projections and memory domains exposed
by the function and its callees. A projected value slot, a storage
region, an observation of its generation, and a custody obligation must
remain distinguishable even when they share an allocation origin.

- Partition named identities by equality. Use strong updates only for a
  singleton storage selection. An access through a summary region needs
  a weak update covering all consistent targets.
- Represent unbounded retained storage by allocation origin and enclosing
  ownership domain. Preserve whether outstanding custody is absent,
  singleton, or summarized. Widening away a name must preserve the
  obligation to destroy its resource.
- An observation of a summarized region requires independent evidence for
  access. A checked operation can establish that evidence by selecting
  an initialized element under the live container's custody. A historical
  name alone conveys neither validity nor authority.
- Join and inclusion must compare the complete abstract state and its
  reachable violations. A candidate cycle invariant is usable only if
  it contains entry and applying every backedge stays within it. Keep
  check failures reachable on paths that never return. Use the same
  transfer rules when solving over symbolic inputs for a summary.

On `686c38825`, the bridge growth, capacity-reserved and straight-line
programs all stop at the aligned acquisition in
`core/platforms/posix/page_mapping.rg`. The stale-alias control stops
there too. None currently reaches the collection operations that would
test the cycle abstraction. The next vertical validation requires
transporting acquisition receipts across the native result boundary and
discharging them when storage is established or released. Preserve
distinct outcomes for failed and successful acquisitions.

## Indirect storage and cyclic boundaries

An observation carries a storage identity and an observed generation. Copying
the value preserves both, including any selection that produced them. An
access consumes the captured observation and the current storage state. The
storage identity selects the current generation, initialization and authority;
the observation does not supply these current properties. An unknown target
still requires proof of the access obligations for every possible destination.

The next representation change is to put storage selections at the graph
boundary alongside value terms. A selection of storage is a value of the
graph, with its own use edges. Loading a property through a selection must
retain a dependency on the current memory version. A store through that same
selection changes the reaching value for overlapping locations. An earlier
load keeps its original memory version. Reduction can distribute a load over
a known conditional location or forward a matching write without discarding
the guard or the observed generation. Conditional writes may replace the
selected singleton's value and must preserve the frame for the other branch.

At a cyclic boundary, only allocation roles and the abstract storage
partitions reachable from the boundary can contribute new identities.
Instantiation within a cycle must resolve those roles to that finite
interface. A recent singleton permits replacement. A summary partition
permits an update that also retains the old possibilities for the other
instances. Its custody state must distinguish at least zero, one and multiple
possible outstanding obligations. A valid observation of an older resource
can be obtained through a verified selection of a currently live owned slot;
the partition identity alone grants neither freshness nor access.

For a cyclic candidate, the check is inclusion of both the initial transition
and one additional traversal. The inclusion comparison must also cover every
reachable safety violation. The production integration remains incomplete
until memory versions and custody survive this comparison for a collection
that allocates, moves, grows and discards storage on failure.

The production flow now applies indirect accesses to the version reaching
their edge. A location term consists of entry storage identities and the
decisions selecting them. The reducer substitutes the reaching property at
each leaf and reuses the same decisions in the check or update. A write
keeps the previous value in branches where the destination is unchanged.
Both operations share the existing effect DAG and publish a single effect
per incoming effect. No list of candidate targets is constructed.

This first representation reduces selections while closing a function.
A leaf without an indexed storage version produces a failed backing
obligation. Keeping an unresolved location and its memory version across a
call requires a published load or update term. Allocation partitions and
the cyclic inclusion check remain separate implementation work. The
current version vector is the existing positional interface and may
still require visiting all outputs to publish an update.

The lowering no longer certifies a single origin for immutable returned
observations by inspecting initializers and callee summaries. Copies
transport the captured values and local projection rejects any surviving
dependency on a lexical entry. Calls that still require positional storage
bindings can reject a transported reference until their bindings consume
location terms.

Historical custody has a finite powerset of outstanding counts: zero, one,
and at least two. Aging a live recent owner adds one to the historical
count. Consuming a verified selection from a partition with at least two
owners leaves either one or at least two. An empty alternative contributes
a possible violation. Only an effect that proves disposal of every owner
can set a partition to empty unconditionally. These counts carry no
information about generation equality or referent identity.

## Storage boundary and execution metadata

Storage identity and temporal validity belong to the effect graph. The library
chooses physical addresses, allocation strategies, release routines and record
layouts. A trusted boundary must certify the exact range and the rights it
introduces. An integer address carries neither a receipt nor permission.

| Operation | Effect on the storage model |
| --- | --- |
| Acquire | Produce a linear receipt for a physical extent on the success edge. |
| Establish | Consume the receipt and publish a storage identity, initial generation, authority and custody. Contents start vacant unless there is independent initialization evidence. |
| Derive | Select a typed subregion from a live source and an extent proof. Retain the source generation and restrict authority to the selected region. |
| Depend | Preserve a temporal dependency without accessing or initializing its bytes. |
| Initialize and transfer | Update occupancy and carry custody and dependencies with the value. Strong updates need a singleton selection. |
| Destroy | Compose the selected destructor and consume its value custody on normal completion. |
| Invalidate | End observed generations without discharging custody. |
| Retire | Consume storage custody after its release obligation is satisfied or transferred, and end temporal access. |

The primitive boundary should return independent semantic values. Library code
then constructs its own aggregates by ordinary moves and copies. In particular,
a primitive returning an entire library record requires the checker to know
both its layout and how to reconstruct its dependencies. The compositional
lowering for that record is removed. Reintroduce establishment through an
explicit receipt, a selected extent and explicit results before extending
allocation coverage.

Static storage starts with authority and a lifetime supplied by the enclosing
frame or module. Dynamic storage obtains them at establishment. Thereafter
the same access, observation and custody rules apply. Heap release consumes
the physical release obligation. Arena retirement ends the child's lifetime
while physical release belongs to the enclosing reservation. Pool reuse ends
the old generation before publishing the replacement. Repeated establishment
at a cycle boundary uses the recent and historical partitions regardless of
the physical provider. The historical count preserves destruction obligations.
Checking an individual observation still requires separate liveness evidence.

### Execution metadata inventory

- Native cleanup flags select which destructors execute after control-flow joins,
  moves and partial replacements. This is runtime state when initialization
  differs between concrete executions. A backend can specialize flags whose
  value or target is statically determined at every use.
- The native companion is a private 40-byte record on the supported 64-bit
  targets. Its pointers locate cleanup flags and companions for nested
  reference values, and its owner pointer, refresh function and projection
  offset let an indirect write update ancestor cleanup state. These fields
  locate runtime state. Ordinary lifetime checks in the effect graph do
  not need the companion. Leaf-wise specialization would require proving
  that every consumer can recover the same cleanup targets across copies,
  alias selection, calls and partial writes.
- Native preparation checks the reservation geometry, clears the cleanup flags
  and reference companions, and writes the two stride words. It leaves
  alignment padding untouched. Types without either form of execution state
  have no metadata prefix. Prepared reference recovery checks
  the shape and index before deriving the addresses of flags and companions.
  The shape and bounds guards are candidates for removal only when the
  establishment boundary already certifies those exact invariants through
  projection and reuse. The runtime index and current cleanup state can
  still be needed to execute the operation.
- Bytecode uses the same geometry to check the prefix but prepares a VM-owned
  reservation with a physical layout, a logical value layout and optional
  cleanup state. Prepared reference recovery uses the acquisition identity,
  range and index to select that reservation. This VM bookkeeping also
  enforces the interpreter's own memory boundary and must be audited
  independently of native code generation.

The validation cases are heap acquisition success and failure, arena
retirement with live aliases, pool reuse followed by a stale access, partial
cleanup through static projections, and a growing collection that retains
owners from repeated acquisitions. These exercise the same operations through
different lifetime and release policies.

### Collection baseline after symbolic storage selection

The Debug frontend at `27502c3d8` was run serially with `--frontend-jobs 1`.
All three bridge controls stopped at the call to
`trusted_establish_allocation` in `Allocation.rg`. The control for an expired
view, `29X_dynamic_array_growth_invalidates_old_alias`, stopped at the same
call.

| Program | Elapsed | Peak RSS |
| --- | ---: | ---: |
| Bridge growth loop | 1.21 s | 122 MiB |
| Bridge with capacity reserved | 0.73 s | 102 MiB |
| Bridge straight line | 0.77 s | 102 MiB |
| Expired view control | 0.85 s | 101 MiB |

These runs measure the path to rejection. They provide no evidence about the
outcome or cost of analyzing the collection loop or detecting its expired view.
The missing bridge is from the trusted physical extent to the graph's receipt
consumption and storage establishment. The legacy call returns an entire
library owner, whereas the graph operation consumes a receipt and publishes
facts for one storage region. The language boundary therefore needs to carry
the authenticated extent and the resulting storage or observation separately
from the library's release policy. A scalar address and a live anchor alone
cannot certify that extent. Code generation needs the address and any dynamic
cleanup state, while the receipt's abstract identity is used by the checker.

### Establishment and release policy

The compiler boundary for independent storage is now the private
`_establish_storage(address, size, alignment, root)`. Its result is a raw
pointer. The range guards in its body reject invalid representations. The
registry requires a live parent and consumption of the address receipt.
Neither the parent nor a successful arithmetic check proves containment.

Argi packages a selected range with a release operation in
`_bind_storage_release`. An arena selects from existing backing and passes
its domain as parent. The independent path passes the pointer returned by
establishment. Both use the same parent for the optional backing observation.
The library still has to justify that selection and match the release policy.
Packaging alone cannot establish storage.

Lowering still rejects independent establishment. Before enabling it, tie the requested
extent to the authenticated acquisition, preserve the parent generation and
retain the resulting custody on the region. Copying a raw pointer may carry
its origin but must never duplicate custody or authorization. The separate
legacy typed slot interface still projects the backing observation from an
Allocation and remains to be replaced together with its backend consumers.

Inherited storage uses ordinary primitive lowering to evaluate the arguments,
validate the parent observation and consume the acquisition receipt. A retained
raw address carries the parent identity, generation snapshot and backing
validity through the same observation ports as a borrowed handle. These name
the lifetime dependency, not the physical address. They confer neither
dereference authority nor a new acquisition. Discarding the address removes
the result ports but leaves both checks and consumption intact.

The frontend exercises a native acquisition, returning its inherited address
under a live caller parent, and a second forwarding call that would let the
address escape a lexical parent. This covers whole addresses. Tracking
dependencies across extraction and reconstruction of integer addresses
remains separate from whole-value transport.

### Storage operands at the executor boundary

The library now supplies the authorized extent separately from the requested
prefix. The private establishment operation checks range representation and
containment. The library passes release geometry at construction, including
when a provider grants a smaller prefix. Binding the extent to the physical
acquisition is still an obligation of trusted core.

Slot selection and metadata preparation take an ephemeral `_StorageWindow`
value. It has eight native words describing the physical interval and
alignment, the visible interval, the prepared state token, stride and count.
LLVM and bytecode check this fixed ABI. Neither searches the library owner,
decodes its optional extent or retains field paths. The VM still intersects
the two ranges and resolves the live acquisition. Logical indices remain
separate because zero-sized values can share a physical address.

This removes the synthetic optional byte reference from each owner. There
is no persistent window per slot. Passing a window by value can still cost
a temporary and argument copies. The operand list is not proof of authority.
Independent establishment, selection and preparation must remain unavailable
to safety until custody and backing dependencies reach the actual operations.
Selection must retain both the region generation and the caller's anchor.
A successful representation check cannot establish occupancy.

The obsolete decision-transformer graph and its benchmark mode were removed
with the field-based slot transfer. Tests internal to that engine are no
longer run. Independent observation, executor and compositional graph tests
remain. The heap prefix, arena baseline and bridge controls still fail at
independent establishment. Backend validation alone does not verify these
programs.

### Checking a range before typed selection

The physical interval and its temporal observation must travel together up
to the range check. A numeric base alone cannot distinguish reuse after
retirement. The library passes its original raw observation to
`_require_storage_range`. The graph follows the same two observations as
retirement (region and parent) without consuming custody. Ordinary Argi
code checks containment against the supplied extent. The extent remains a
trusted input from the provider. Neither operation creates an initialized
element or authorizes dereferencing a raw address.

The native loop probe uses the real zeroed C heap acquisition and release,
with an eight-byte reservation and a four-byte subrange. The range at
offset two succeeds and the range at offset six aborts. The frontend also
rejects selecting through an alias after retirement. The probe injects the
loop into a private copy of bundled core so it can call private operations.
It does not prove typed selection, cleanup through an erased provider or
arena suballocation. In particular an inherited parent cannot stand in for
a separately acquired child. Physical release still relies on the trusted
provider to use the correct address.

### Selection and dependencies of an unresolved position

The typed selector consumes a checked window and an independent anchor.
The window's raw base retains its original observation. The registry names
the base by an input projection. The address and optional index still
participate in the explicit Argi range and geometry checks.

The result carries a product of the backing and anchor observations. Its
origin and snapshot each use the same binary DAG constructor. Rebinding
substitutes both operands, and dead output elimination drops both edges.
At a call boundary the caller validates the acquisition and its parent for
a projected raw input. A forwarded copy still has to match the formal's
entry generation. This does not let the copy retire the formal's storage.

Equal products can denote different positions, including zero-sized
elements at the same address. Interning a product therefore proves no
position equality. A product alone cannot discharge a generation
comparison, grant authority or supply occupancy. The scalar execution
oracle reports an unresolved output and rejects it as concrete input.
The remaining obligation for element access is to represent the selected
position and its own current generation independently of both lifetimes.

The typed heap loop checks selection and owner cleanup on repeated
success and failure. It does not initialize, move out or destroy a stored
element. The collection destructor reaches the opaque move out operation.

### Plain payload transfers at the opaque boundary

For payloads represented solely by initialization, the storage-aware
trusted moves assert the required element occupancy (empty on insertion,
live on extraction). They still require the domain to be live, the
selection's two snapshots to match and the backing to be readable and
writable. Parent validation uses the same acquisition path as retirement.
The transfer consumes the selected handle. It does not update the
occupancy of the enclosing allocation or refresh the generation of any
other observation. The extracted plain value becomes initialized.

This is conditional on the explicit trusted bookkeeping contract. Clearing
one handle does not invalidate all its copies. Reselection and aliases
still require the programmer to maintain exactly-once transfer. Ordinary
dereference remains unsupported for unresolved positions. Payloads with
custody or observations need actual transport of hidden state before
these rules can apply to them.

The native loop acquires four words, selects the first, inserts 42,
selects again, extracts and checks 42, then runs owner cleanup. The probe
observed 10,000 matched acquisitions and releases, and zero releases when
all 10,000 requests failed. No assumption of zero initialization is valid.

## Places and observations at the effect boundary

A place denotes a storage selection. An observation names that selection
and records the versions on which its use depends. Copying an observation
preserves the captured versions. Loading through it compares those versions
with current storage before checking occupancy and access authority.

For a stable borrow into an owned field, the graph now carries both the
parent snapshot and a pair of terms for the selected owner. Its origin
names the field's version coordinate. Its observed version holds the
value read from that coordinate at capture. Copies transport the pair
from their producer. At a use with a statically resolved target, the
graph checks the expected position and version independently. Matching
tokens alone cannot establish that the consumer selected the right field.
The position check reduces by the same identity rules as other graph
checks, including after substitution.

A descendant such as left.digit
depends on left. A move transfers custody without transferring the place's
version. Reinitializing a vacant field produces a fresh version and updates
only the writing observation. An older observation must fail even though
the field is occupied again. The version is a symbolic term with no
runtime representation.

The current implementation still resolves a structural path in lowering.
It handles a stable, exact owner selection and a prepared owner without
additional transported leaves. The cleanup edge requires vacancy.
A live destination needs composition of its destructor before commit.
This is not a general proof for conditional targets or overlapping paths.

The next representation change should make projection a graph operation
on storage identities. For a conditional base, project both arms under
the original guard. Preserve that guard for the selected version, updates
and access obligations. Keep the parent dependency even if a field's
identity reduces to a constant. A path through a stored reference loads
its observation before continuing. Substitution may identify two bases,
so independent field writes require layout evidence or a symbolic overlap
condition. Once these terms are available, remove the saved selection
paths. Destructor dependencies and custody already use the same path.

Version validation now reads through the reaching origin. For a selected
field it maps each origin leaf to the current version of that position
and compares the resulting term with the saved snapshot. A join can
therefore select either of two fields and retain one shared decision
through subsequent renewal. The graph test renews each possible target
and checks both outcomes of that decision.

This temporal check grants neither custody nor access. Root observations
still require a backing check. While custody updates use a structural
path, lowering also requires the reaching origin to match that path.
Conditional field **selection** in the graph does not yet imply general
conditional field **mutation** in the frontend.

Availability checks follow the same selected position as version checks.
A query reads the current custody token and compares it with vacancy using
the ordinary direct check rule. A query cannot move the token, authorize
an access, renew an observation or discharge a destructor. The joined
field test varies the selected field, renewed field, both custody bits and
required availability independently. It checks diagnostic order and
preservation of both custody tokens on normal return.

The frontend uses this query for the observed owner on reads, destruction
and vacancy checks before replacement. Overlapping ancestors and descendants
remain separate obligations. Mutation still requires the structural target
and its location proof.

## Committing through a selected position

A prepared owner enters a vacant field under the same decision that
selected its version and custody. The commit checks the reaching vacancy
and source token, clears the source, and writes the token and a single
fresh generation to the selected position. Only the writer receives the
new snapshot. The preceding access checks are still responsible for
validating the old observation and the parent's authority. The graph
does not run cleanup or establish authority as a side effect of a move.

This uses the ordinary decision-leaf write operation. Value coordinates
are independent slots, including saved snapshots. Only storage properties
that follow aliasing reflect a write to other coordinates. Consequently,
when binding a call, merging two independent field coordinates with an
update cannot be implemented by taking the last output. Until the graph
can resolve such interactions it reports UnsupportedProjection unless
both outputs forward their own inputs. This applies within one phase
of a call. Consuming an input and later publishing the result to that
same place is ordered and remains valid. This is a precision limit, not
a language-level exclusivity rule.

The joined-field test varies both destinations and all eight combinations
of source and destination custody. It checks the original graph and a call
with swapped field coordinates. The frontend still needs a stable path to
establish the parent, check overlap and select old-value cleanup.

### Replacing backing at a repeated call site

A caller can pass the previous result of a site back into that site. The
callee may read it before establishing its successor. Searching the caller
for a spare retired region made this depend on unrelated allocation sites.

For replacement through a borrowed owner, reserve one private scratch
region in the function interface. Bind a colliding result there and apply
the ordinary call, including vacancy and separation checks. On normal
return the scratch region can remain vacant (including a failed acquisition).
Otherwise the previous region must have no live backing, occupancy or
custody. Exchange both private names throughout the graph, including
observations and checks. This is a permutation of local names only.
It cannot rename entry values or turn an old snapshot into a new one.
Reject unresolved coexistence. This bounds the temporary identities for
one replacement at a time. It does not summarize collections of live owners.

Retaining a generation as a key for reflecting writes does not itself
require a valid raw address. A backing access retains a backing check.
When a binding has no storage identity, omit its output from the live
roots but keep all checks and all dependencies of the remaining outputs.
A surviving alias predicate with no target still fails composition.

A Debug CLI run with one frontend worker and CAllocator grew a borrowed
array from capacity one, checked its length and popped 1,000 values in
reverse order. Compilation took 11.62 s and 1,457,448 KiB peak RSS.
The inline control took 1.55 s and 232,444 KiB. A second call at another
site raised the total to 12.97 s and 1,636,936 KiB. These are individual
runs, including the frontend and backend. A diagnostic trace during
development showed 489 alternatives at the append boundary. Bounded
storage names alone do not control the number of paths. Investigate which
alias and control predicates survive projection before extending this
representation to more storage operations.

### Diagnostic identity at joins

Diagnostic provenance is part of the observable effect. Previously, binding
the same check from two alternatives of a single call allocated two IDs.
The solver correctly distinguished those IDs, but the difference came from
traversal order. Compacting the diagnostics after closure was too late.

Intern the full site (operation, call, step and deferred failure) in the
function while lowering. Use the same projection for calls and publication.
Predicate terms, guard order and effects still participate in inclusion.
Sharing a diagnostic ID alone never implies equivalent checks.

The append trace above dropped from 489 to 21 alternatives. Three Debug
builds without tracing, using the same CLI and one frontend worker, took
1.27, 1.28 and 1.29 seconds with 186,300 to 187,664 KiB peak RSS. The
two-call case took 1.36 seconds and 200,468 KiB. Both executables passed
the element and length checks. These are local whole-build measurements
with frontend caching enabled. They do not establish a bound on the number
of semantically distinct alternatives.
