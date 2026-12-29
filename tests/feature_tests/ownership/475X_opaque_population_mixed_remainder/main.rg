row := import("../../_support/opaque_row")

main := () -> () {
    p :: Int32 = 0
    q :: Int32 = 0
    ffi ::= ForeignFunctionInterface()
    heap :: CAllocator = (.ffi = $&ffi)
    attempt ::= allocate#(.t: row.Item)(.self = $&heap, .count = 2)
    match attempt {
        ..error _ { abort }
        ..ok ~owner {
            trusted_opaque_mark_empty($&owner)
            a ::= row.Item($&p, 1)
            row.put($&owner, 0, ~a)
            b ::= row.Item($&q, 10)
            selected ::= row.relay_insert_take($&owner, ~b, 0).value
            -- A successful selection still leaves exactly one obligation.
            trusted_opaque_mark_empty(.storage = $&owner)
            deinit($&selected)
        }
    }
}
