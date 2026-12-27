row := import("../../_support/opaque_row")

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
    b ::= row.take(owner, 1 - start).value
    trusted_opaque_mark_empty(.storage = owner)
    -- Only a runs cleanup. Either observation may have reached it.
    relocate($&q, $&alt)
    deinit($&a)
    abort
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
