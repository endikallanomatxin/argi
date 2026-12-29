providers := import("../../_support/virtual_reservation")

main := () -> () {
    ffi ::= ForeignFunctionInterface()
    memory ::= Memory(.ffi = $&ffi)
    gate :: Int32 = 1
    provider ::= providers.Gated(11, $&memory, &gate)
    handle ::= Virtual#(providers.PageSource)(&provider)
    moved :: Int32
    relocate(.source = $&gate, .destination = $&moved)
    attempt ::= providers.request(&handle)
    match attempt {
        ..error _ { abort }
        ..ok ~owner {
            deinit(.self = $&owner)
        }
    }
}
