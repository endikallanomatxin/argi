read := (.left: &Int32, .right: &Int32) -> (.result: Int32) {
    result = left& + right&
}

main := () -> () {
    ffi ::= ForeignFunctionInterface()
    provider ::= ThreadedExecutor(.ffi = $&ffi)
    assume executor ::= Virtual#(Executor)($&provider)
    value :: Int32 = 21
    other ::= unwrap_or_abort(.value = async#(read)(.args = (.left = &value, .right = &value)))
    pending ::= unwrap_or_abort(.value = async#(read)(.args = (.left = &value, .right = &value)))
    if value != 21 { abort }
    if unwrap_or_abort(await($&pending)) != 42 { abort }
    value = 1
    if unwrap_or_abort(await($&other)) != 42 { abort }
    value = 7
    if value != 7 { abort }
}
