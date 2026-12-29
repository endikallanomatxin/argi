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
    attempt ::= allocate#(.t: row.Item)(.self = $&heap, .count = 1)
    match attempt {
        ..error _ { abort }
        ..ok ~left {
            next ::= allocate#(.t: row.Item)(.self = $&heap, .count = 1)
            match next {
                ..error _ { abort }
                ..ok ~right {
                    first ::= row.Item($&p, 1)
                    second ::= row.Item($&q, 10)
                    pair ::= row.round_trip($&left, $&right, ~first, ~second).value
                    selected ::= relay.apply(handle, ~pair.one)
                    other_item ::= relay.apply(other_handle, ~pair.two)
                    pending ::= unwrap_or_abort(.value = async#(relay.write)(.args = (.counter = selected.counter)))
                    deinit($&other_item)
                    relay.finish(.work = ~pending)
                    deinit($&selected)
                }
            }
        }
    }
    if p != 43 { abort }
    if q != 10 { abort }
}
