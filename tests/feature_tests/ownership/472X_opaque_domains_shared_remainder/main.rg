row := import("../../_support/opaque_row")

main := () -> () {
    n :: Int32 = 0
    ffi ::= ForeignFunctionInterface()
    heap :: CAllocator = (.ffi = $&ffi)
    attempt ::= allocate#(.t: row.Item)(.self = $&heap, .count = 3)
    match attempt {
        ..error _ { abort }
        ..ok ~owner {
            trusted_opaque_mark_empty($&owner)
            a ::= row.Item($&n, 1)
            row.put($&owner, 0, ~a)
            b ::= row.Item($&n, 10)
            row.put($&owner, 1, ~b)
            c ::= row.Item($&n, 100)
            row.put($&owner, 2, ~c)
            items ::= row.drain_pair($&owner).value
            abort
        }
    }
}
