Holder := (.p: $&Int32, .w: ExecutionWitness)
main := () -> () {
    cell :: Int32 = 1
    ref ::= $&cell
    other :: Int32 = 0
    next ::= $&other
    second ::= execution_begin(.storage = next)
    if true {
        witness ::= execution_begin(.storage = ref)
        holder :: Holder = (.p = ref, .w = ~witness)
        trusted_execution_complete(.storage = next, .witness = ~holder.w)
        trusted_execution_complete(.storage = holder.p, .witness = ~second)
    }
    cell = 2
}
