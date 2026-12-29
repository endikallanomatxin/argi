row := import("../../_support/opaque_row")

run := (.owner: $&Allocation) -> () {
    p :: Int32 = 0
    q :: Int32 = 0
    r :: Int32 = 0
    first ::= row.Item($&p, 1)
    second ::= row.Item($&q, 2)
    third ::= row.Item($&r, 4)
    trusted_opaque_mark_empty(owner)
    row.put(owner, 0, ~first)
    row.put(owner, 1, ~second)
    row.put(owner, 2, ~third)
    i :: UIntNative = 0
    while i < 3 {
        row.visit_pair(owner, i, 2 - i)
        i = i + 1
    }
    -- Replacing one owner after the loop must not restore its old token.
    fourth ::= row.Item($&p, 8)
    previous ::= row.replace_item(owner, 1, ~fourth).previous
    deinit($&previous)
    if q != 2 { abort }
    a ::= row.take(owner, 1).value
    deinit($&a)
    if p != 8 { abort }
    b ::= row.take(owner, 0).value
    deinit($&b)
    c ::= row.take(owner, 2).value
    deinit($&c)
    -- Only a discarded temporary could still be observing this counter.
    moved :: Int32
    relocate($&r, $&moved)
    trusted_opaque_mark_empty(owner)
    if p != 9 { abort }
    if moved != 4 { abort }
}

main := () -> () {
    ffi ::= ForeignFunctionInterface()
    heap :: CAllocator = (.ffi = $&ffi)
    attempt ::= allocate#(.t: row.Item)(.self = $&heap, .count = 3)
    match attempt {
        ..error _ { abort }
        ..ok ~owner { run($&owner) }
    }
}
