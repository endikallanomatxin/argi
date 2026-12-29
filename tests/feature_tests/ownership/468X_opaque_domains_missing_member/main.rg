row := import("../../_support/opaque_row")

run := (.left: $&Allocation, .right: $&Allocation) -> () {
    p :: Int32 = 0
    q :: Int32 = 0
    trusted_opaque_mark_empty(left)
    trusted_opaque_mark_empty(right)
    a ::= row.Item($&p, 1)
    b ::= row.Item($&q, 2)
    row.deposit(left, right, ~a, ~b)
    earlier ::= row.take(right, 0).value
    -- A valid first member cannot supply the missing second one.
    pair ::= row.withdraw(left, right).value
    abort
}

main := () -> () {
    ffi ::= ForeignFunctionInterface()
    heap :: CAllocator = (.ffi = $&ffi)
    attempt ::= allocate#(.t: row.Item)(.self = $&heap, .count = 1)
    match attempt {
        ..error _ { abort }
        ..ok ~left {
            next ::= allocate#(.t: row.Item)(.self = $&heap, .count = 1)
            match next {
                ..error _ { abort }
                ..ok ~right { run($&left, $&right) }
            }
        }
    }
}
