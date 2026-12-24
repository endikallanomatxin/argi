begin := (.p: $&Int32) -> (.result: ExecutionWitness) { result = execution_begin(.storage = p) }
finish := (.p: $&Int32, .w: ExecutionWitness) -> () { trusted_execution_complete(.storage = p, .witness = ~w) }
main := () -> () {
    cell :: Int32 = 1
    other :: Int32 = 0
    ref ::= $&cell
    next ::= $&other
    while cell < 4 {
        one ::= begin(ref)
        two ::= begin(next)
        finish(next, ~two)
        next&= cell
        finish(ref, ~one)
        ref&= ref& + 1
    }
    if cell != 4 { abort }
}
