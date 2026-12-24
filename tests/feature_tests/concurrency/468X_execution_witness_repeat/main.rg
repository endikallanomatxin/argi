main := () -> () {
    cell :: Int32 = 1
    ref ::= $&cell
    witness ::= execution_begin(.storage = ref)
    trusted_execution_complete(.storage = ref, .witness = ~witness)
    trusted_execution_complete(.storage = ref, .witness = ~witness) -- repeated
    ref&= 42
    if cell != 42 { abort }
}
