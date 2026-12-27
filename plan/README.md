# Development plans

Start with [0.5](0.5.md) for priorities. [0.6](0.6.md) collects exploratory
workloads. Only version plans schedule work. Language rules live in
[description](../description/) and repeatable measurements belong in
[compiler performance](../docs/compiler-performance.md).

## Safety

| Question | Working document |
| --- | --- |
| What does safety require? | [Architecture](resource_authority.md), [adopted interface rules](resource_authority.md#adopted-interface-rules) |
| How should the compiler implement it? | [From operand to checked effect](compiler.md#implementing-a-transition), [publication](compiler.md#publication-and-invalidation) |
| What must a programmer say explicitly? | [Responsibilities](0.5.md#what-an-argi-programmer-should-have-to-say), [manual obligations](resource_authority.md#when-to-ask-the-programmer) |
| Where could it fail as a whole? | [Architecture gates](0.5.md#architecture-gates), [compiler costs](compiler.md#performance-validation), [executor independence](concurrency.md#executor-independence) |
| What does the current compiler demonstrate? | [Integration and acceptance](safety_consolidation.md#cross-boundary-evidence) |
| What should the checker infer, verify or trust? | [Inference boundary](sparse_effect_graph.md#inference-boundary), [opaque storage audit](safety_consolidation.md#opaque-storage-audit) |
| What does a graph mean and when may it shrink? | [Compositional effects](sparse_effect_graph.md) |
| What if a reference can select different cells? | [Target coverage](reference_target_coverage.md) |
| How could cycles close without accumulating histories? | [Finite interfaces and proof obligations](sparse_effect_graph.md#proposed-finite-interface) |
| How do calls capture and authorize storage? | [Virtual capabilities](virtual_capabilities.md), [contract members](contract_members.md), [execution safety](virtual_execution_safety.md) |
| Who can move, use or destroy a value across executions? | [Transfer](transferability.md), [concurrency design](concurrency.md) |
| Where are the small programs? | [Reproducer guide](safety_repros/README.md), [boundary examples](examples/) |

## Other work

- [Compiler and execution](compiler.md), [C interoperability](c_interop.md)
- [Core library](core_foundations.md), [module distribution](module_distribution_model.md)
- [Contract operation interfaces](contract_operation_interfaces.md) is a proposal.

Update a gate when its evidence changes. Move a stable regression into the
[test suite](../docs/testing.md). Remove completed work from the roadmap.
Use Git history for superseded designs and investigation logs. For example,
`git show 6e97b4394:plan/sparse_effect_graph.md` retrieves the experiments
behind the current graph.
