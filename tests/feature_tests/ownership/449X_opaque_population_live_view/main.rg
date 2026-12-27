row := import("../../_support/opaque_row")

run := (.owner: $&Allocation, .start: UIntNative) -> () {
    p :: Int32 = 3
    q :: Int32 = 7
    first ::= row.View($&p, 3)
    second ::= row.View($&q, 7)
    trusted_opaque_mark_empty(.storage = owner)
    row.put_view(owner, 0, ~first)
    row.put_view(owner, 1, ~second)
    a ::= row.take_view(owner, start).value
    trusted_opaque_mark_empty(owner)
    abort
}

main := () -> () {
    ffi ::= ForeignFunctionInterface()
    heap :: CAllocator = (.ffi = $&ffi)
    attempt ::= allocate#(.t: row.View)(.self = $&heap, .count = 2)
    match attempt {
        ..error _ { abort }
        ..ok ~owner {
            run($&owner, 0)
            run($&owner, 1)
        }
    }
}
