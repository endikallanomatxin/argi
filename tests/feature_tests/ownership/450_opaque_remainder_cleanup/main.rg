row := import("../../_support/opaque_row")

finish := (.item: row.Item) -> () {
    moved ::= ~item
    deinit($&moved)
}
move_counter := (.from: $&Int32, .to: $&Int32) -> () { relocate(from, to) }

run := (.owner: $&Allocation, .start: UIntNative, .p: $&Int32) -> () {
    spare :: Int32 = 4
    q :: Int32 = 0
    moved :: Int32
    first ::= row.Item(p, 1)
    second ::= row.Item($&q, 10)
    third ::= row.Item(p, 100)
    trusted_opaque_mark_empty(.storage = owner)
    row.put(owner, 0, ~first)
    row.forward(owner, 1, ~second)
    row.put(owner, 2, ~third)

    -- Separate tokens may share a counter. Retiring a carrier does
    -- not retire its captures, even when another member observes them.
    a ::= row.returned(owner, start).value
    deinit($&a)
    move_counter($&spare, $&moved)
    b ::= row.take(owner, 1 - start).value
    finish(~b)
    if p& != 1 { abort }
    if q != 10 { abort }
    if moved != 4 { abort }

    c ::= row.take(owner, 2).value
    local ::= ~c
    deinit($&local)
    trusted_opaque_mark_empty(.storage = owner)
    if p& != 101 { abort }
}

main := () -> () {
    ffi ::= ForeignFunctionInterface()
    heap :: CAllocator = (.ffi = $&ffi)
    attempt ::= allocate#(.t: row.Item)(.self = $&heap, .count = 3)
    match attempt {
        ..error _ { abort }
        ..ok ~owner {
            p :: Int32 = 0
            run($&owner, 0, $&p)
            q :: Int32 = 0
            run($&owner, 1, $&q)
        }
    }
}
