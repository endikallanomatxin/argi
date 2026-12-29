row := import("../../_support/opaque_row")

mix := (.owner: $&Allocation, .fresh: row.View, .index: UIntNative) -> (.value: row.View) {
    row.put_view(owner, 1, ~fresh)
    value = row.take_view(owner, index).value
}

via := (.owner: $&Allocation, .fresh: row.View, .index: UIntNative) -> (.value: row.View) {
    value = mix(owner, ~fresh, index).value
}

main := () -> () {
    p :: Int32 = 0
    q :: Int32 = 0
    ffi ::= ForeignFunctionInterface()
    heap :: CAllocator = (.ffi = $&ffi)
    attempt ::= allocate#(.t: row.View)(.self = $&heap, .count = 2)
    match attempt {
        ..error _ { abort }
        ..ok ~owner {
            trusted_opaque_mark_empty($&owner)
            a ::= row.View($&p, 1)
            row.put_view($&owner, 0, ~a)
            b ::= row.View($&q, 10)
            selected ::= via($&owner, ~b, 1).value
            other ::= row.take_view($&owner, 0).value
            trusted_opaque_mark_empty($&owner)
            alt :: Int32
            relocate($&q, $&alt)
            if selected.counter& != 0 { abort }
            abort
        }
    }
}
