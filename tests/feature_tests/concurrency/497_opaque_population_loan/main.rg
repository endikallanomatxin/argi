row := import("../../_support/opaque_row")
relay := import("../../_support/opaque_relay")

main := () -> (.status_code: Int32 = 0) {
    p :: Int32 = 0
    q :: Int32 = 0
    ffi ::= ForeignFunctionInterface()
    provider ::= ThreadedExecutor(.ffi = $&ffi)
    assume executor ::= Virtual#(Executor)($&provider)
    cell ::= relay.Cell(1)
    handle ::= Virtual#(relay.Relay)(&cell)
    other ::= relay.Other(2, false)
    other_handle ::= Virtual#(relay.Relay)(&other)
    heap :: CAllocator = (.ffi = $&ffi)
    attempt ::= allocate#(.t: row.Item)(.self = $&heap, .count = 2)
    match attempt {
        ..error _ { abort }
        ..ok ~owner {
            first ::= row.Item($&p, 1)
            second ::= row.Item($&q, 10)
            trusted_opaque_mark_empty(.storage = $&owner)
            row.put($&owner, 0, ~first)
            row.forward($&owner, 1, ~second)
            a ::= row.take($&owner, 0).value
            selected ::= relay.apply(handle, ~a)
            pending ::= unwrap_or_abort(.value = async#(relay.write)(.args = (.counter = selected.counter)))
            b ::= row.returned($&owner, 1).value
            trusted_opaque_mark_empty(.storage = $&owner)
            other_item ::= relay.apply(other_handle, ~b)
            deinit(.self = $&other_item)
            relay.finish(.work = ~pending)
            deinit(.self = $&selected)
        }
    }
    if p != 43 { abort }
    if q != 10 { abort }
}
