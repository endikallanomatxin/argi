copy := (.left: &Int32, .right: $&Int32) -> (.result: Int32) {
    right& = left&
    result = right&
}

main := () -> () {
    ffi ::= ForeignFunctionInterface()
    provider ::= ThreadedExecutor(.ffi = $&ffi)
    assume executor ::= Virtual#(Executor)($&provider)
    value :: Int32 = 21
    pending ::= unwrap_or_abort(.value = async#(copy)(.args = (.left = &value, .right = $&value)))
    _ = unwrap_or_abort(await($&pending))
}
