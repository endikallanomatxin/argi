row := import("../../_support/opaque_row")

Pair := (.one: row.Item, .two: row.Item)

pick := (.owner: $&Allocation, .a: row.Item, .b: row.Item, .start: UIntNative) -> (.value: Pair) {
    trusted_opaque_mark_empty(owner)
    row.put(owner, 0, ~a)
    row.put(owner, 1, ~b)
    x ::= row.returned(owner, start).value
    y ::= row.take(owner, 1 - start).value
    trusted_opaque_mark_empty(owner)
    value = Pair(~x, ~y)
}

run := (.owner: $&Allocation) -> () {
    p :: Int32 = 0
    q :: Int32 = 0
    a ::= row.Item($&p, 1)
    b ::= row.Item($&q, 2)
    x ::= pick(owner, ~a, ~b, 1).value
    -- The second call uses the opposite order while both earlier owners live.
    c ::= row.Item($&p, 4)
    d ::= row.Item($&q, 8)
    y ::= pick(owner, ~c, ~d, 0).value
    deinit($&x.one)
    deinit($&y.one)
    if p != 4 { abort }
    if q != 2 { abort }
    deinit($&x.two)
    deinit($&y.two)
    if p != 5 { abort }
    if q != 10 { abort }
}

main := () -> () {
    ffi ::= ForeignFunctionInterface()
    heap :: CAllocator = (.ffi = $&ffi)
    attempt ::= allocate#(.t: row.Item)(.self = $&heap, .count = 2)
    match attempt {
        ..error _ { abort }
        ..ok ~owner { run($&owner) }
    }
}
