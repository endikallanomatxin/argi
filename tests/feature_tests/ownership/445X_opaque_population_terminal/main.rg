row := import("../../_support/opaque_row")

end := (.source: $&Int32, .destination: $&Int32) -> () {
    relocate(source, destination)
    abort
}

run := (.owner: $&Allocation, .start: UIntNative) -> () {
    alt :: Int32
    p :: Int32 = 0
    q :: Int32 = 0
    first ::= row.Item($&p, 3)
    second ::= row.Item($&q, 7)
    trusted_opaque_mark_empty(.storage = owner)
    row.put(owner, 0, ~first)
    row.forward(owner, 1, ~second)
    a ::= row.returned(owner, start).value
    -- A terminal path still owes the remaining member its lifetime.
    end($&q, $&alt)
}

main := () -> () {
    ffi ::= ForeignFunctionInterface()
    heap :: CAllocator = (.ffi = $&ffi)
    attempt ::= allocate#(.t: row.Item)(.self = $&heap, .count = 2)
    match attempt {
        ..error _ { abort }
        ..ok ~owner {
            run($&owner, 0)
            run($&owner, 1)
        }
    }
}
