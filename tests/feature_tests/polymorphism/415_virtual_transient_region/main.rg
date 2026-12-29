providers := import("../../_support/virtual_reservation")

write := (.value: $&Int32) -> () { value& = 42 }

main := () -> () {
    ffi ::= ForeignFunctionInterface()
    memory ::= Memory(.ffi = $&ffi)
    gate :: Int32 = 1
    provider ::= providers.Gated(11, $&memory, &gate)
    replacement :: Int32 = 2
    provider.key = &replacement
    handle ::= Virtual#(providers.PageSource)(&provider)
    provider.tag = 12
    inline_provider ::= InlineExecutor(.ffi = $&ffi)
    assume executor ::= Virtual#(Executor)($&inline_provider)
    pending ::= unwrap_or_abort(.value = async#(write)(.args = (.value = $&replacement)))
    _ = unwrap_or_abort(await($&pending))
    attempt ::= providers.request(&handle)
    -- The returned owner has no dependency on this slot or its old target.
    provider.key = &gate
    match attempt {
        ..error _ { abort }
        ..ok ~owner {
            moved :: Int32
            relocate(.source = $&replacement, .destination = $&moved)
            deinit(.self = $&owner)
        }
    }
}
