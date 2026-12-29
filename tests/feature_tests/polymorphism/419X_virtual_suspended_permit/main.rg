providers := import("../../_support/virtual_reservation")

write := (.value: $&Int32) -> () { value& = 42 }

main := () -> () {
    ffi ::= ForeignFunctionInterface()
    memory ::= Memory(.ffi = $&ffi)
    gate :: Int32 = 1
    provider ::= providers.Gated(11, $&memory, &gate)
    handle ::= Virtual#(providers.PageSource)(&provider)
    inline_provider ::= InlineExecutor(.ffi = $&ffi)
    assume executor ::= Virtual#(Executor)($&inline_provider)
    pending ::= unwrap_or_abort(.value = async#(write)(.args = (.value = $&gate)))
    attempt ::= providers.request(&handle)
    _ = unwrap_or_abort(await($&pending))
    match attempt {
        ..error _ { abort }
        ..ok ~owner {
            deinit(.self = $&owner)
        }
    }
}
