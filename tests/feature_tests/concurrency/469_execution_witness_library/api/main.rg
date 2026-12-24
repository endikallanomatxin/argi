Loan := (._storage: $&Int32, ._witness: ExecutionWitness)
begin := (.p: $&Int32) -> (.loan: Loan) {
    witness ::= execution_begin(.storage = p)
    loan = (._storage = p, ._witness = ~witness)
}
finish := (.input: Loan) -> () {
    loan ::= ~input
    trusted_execution_complete(.storage = loan._storage, .witness = ~loan._witness)
}
