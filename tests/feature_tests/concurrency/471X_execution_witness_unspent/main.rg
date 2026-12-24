Holder := (.p: $&Int32, .w: ExecutionWitness)
main := () -> () {
    cell :: Int32 = 1
    ref ::= $&cell
    if true {
        witness ::= execution_begin(.storage = ref)
        holder :: Holder = (.p = ref, .w = ~witness)
    }
    cell = 2
}
