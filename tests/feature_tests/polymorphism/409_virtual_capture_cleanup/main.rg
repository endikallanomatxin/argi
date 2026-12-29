roles := import("../../_support/virtual_roles")
write := (.value: $&Int32) -> () { value& = 42 }
main := () -> () {
    value :: Int32 = 7
    gate :: Int32 = 1
    provider ::= roles.Present(&value, &gate)
    handle ::= Virtual#(roles.Lookup)(&provider)
    guard ::= roles.Guard(handle)
    ffi ::= ForeignFunctionInterface()
    inline_provider ::= InlineExecutor(.ffi = $&ffi)
    assume executor ::= Virtual#(Executor)($&inline_provider)
    pending ::= unwrap_or_abort(.value = async#(write)(.args = (.value = $&gate)))
    _ = unwrap_or_abort(await($&pending))
    deinit(.self = $&guard)
}
