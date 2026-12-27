row := import("../../_support/opaque_row")

run := (.owner: $&Allocation, .start: UIntNative) -> () {
    alt :: Int32
    p :: Int32 = 3
    q :: Int32 = 7
    first ::= row.View($&p, 3)
    second ::= row.View($&q, 7)
    trusted_opaque_mark_empty(.storage = owner)
    row.put_view(owner, 0, ~first)
    row.put_view(owner, 1, ~second)
    a ::= row.take_view(owner, start).value
    b ::= row.take_view(owner, 1 - start).value
    trusted_opaque_mark_empty(.storage = owner)
    relocate($&q, $&alt)
    if a.counter& != a.weight { abort }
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
