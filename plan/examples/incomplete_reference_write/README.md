# Incomplete write destinations (open soundness counterexample)

Compile only. Do not execute this program: `other.reference` can retain a
reference to `temporary` after its storage has ended.

The abstract target set of `target` contains `slot` plus an unknown alternative
returned by `Source.get`. A weak update of `slot.reference` is necessary, but
cannot describe the write to `other.reference`. Clearing `slot.reference`
afterward must not discharge obligations for that uncovered destination.

These are negative controls for [write conservation](../../reference_target_coverage.md#write-conservation-gates).
A failure in System or Virtual setup does not establish that the write was
checked.

- `aliased_inputs/` reads the expired value through another name before
  repairing it. Contrast independent slots and repair before read.
- `repeated_observation/` repairs only the second selection. Compare
  fixture 237, which repairs each observed reference before the next call.
- `caller_read/` moves the read across the return boundary. The obligation
  must survive publication.
