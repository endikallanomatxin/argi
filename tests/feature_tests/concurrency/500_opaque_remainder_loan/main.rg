row := import("../../_support/opaque_row")
relay := import("../../_support/opaque_relay")

main := () -> (.status_code: Int32 = 0) {
    p :: Int32 = 0
    q :: Int32 = 0
    r :: Int32 = 0
    ffi ::= ForeignFunctionInterface()
    provider ::= ThreadedExecutor(.ffi = $&ffi)
    assume executor ::= Virtual#(Executor)($&provider)
    cell ::= relay.Cell(1)
    handle ::= Virtual#(relay.Relay)(&cell)
    other ::= relay.Other(2, false)
    other_handle ::= Virtual#(relay.Relay)(&other)
    heap :: CAllocator = (.ffi = $&ffi)
    attempt ::= allocate#(.t: row.Item)(.self = $&heap, .count = 3)
    match attempt {
        ..error _ { abort }
        ..ok ~owner {
            first ::= row.Item($&p, 1)
            second ::= row.Item($&q, 10)
            third ::= row.Item($&r, 100)
            trusted_opaque_mark_empty(.storage = $&owner)
            row.put($&owner, 0, ~first)
            row.forward($&owner, 1, ~second)
            row.put($&owner, 2, ~third)
            row.visit_pair($&owner, 0, 1)
            a ::= row.take($&owner, 0).value
            selected ::= relay.apply(handle, ~a)
            pending ::= unwrap_or_abort(.value = async#(relay.write)(.args = (.counter = selected.counter)))
            b ::= row.returned($&owner, 1).value
            -- The third member is still hidden when the destructor reads.
            other_item ::= relay.apply(other_handle, ~b)
            deinit(.self = $&other_item)
            relay.finish(.work = ~pending)
            deinit(.self = $&selected)
            last ::= row.take($&owner, 2).value
            trusted_opaque_mark_empty(.storage = $&owner)
            deinit(.self = $&last)
        }
    }
    if r != 100 { abort }
    if p != 43 { abort }
    if q != 10 { abort }
}
