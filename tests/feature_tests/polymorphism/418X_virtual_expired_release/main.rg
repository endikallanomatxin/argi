providers := import("../../_support/virtual_reservation")

main := () -> () {
    ffi ::= ForeignFunctionInterface()
    memory ::= Memory(.ffi = $&ffi)
    gate :: Int32 = 1
    provider ::= providers.Gated(11, $&memory, &gate)
    handle ::= Virtual#(providers.PageSource)(&provider)
    attempt ::= providers.request(&handle)
    match attempt {
        ..error _ { abort }
        ..ok ~owner {
            moved :: ForeignFunctionInterface
            relocate(.source = $&ffi, .destination = $&moved)
            deinit(.self = $&owner)
        }
    }
}
