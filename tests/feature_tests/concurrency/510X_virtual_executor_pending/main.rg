write := (.value: $&Int32) -> () { value& = 42 }

run := (.selected: Virtual#(Executor)) -> () {
    assume executor ::= selected
    value :: Int32 = 1
    pending ::= unwrap_or_abort(.value = async#(write)(.args = (.value = $&value)))
    value = 2
    _ = unwrap_or_abort(await($&pending))
}

main := () -> () {
    ffi ::= ForeignFunctionInterface()
    threaded ::= ThreadedExecutor(.ffi = $&ffi)
    inline_provider ::= InlineExecutor(.ffi = $&ffi)
    first ::= Virtual#(Executor)($&inline_provider)
    second ::= Virtual#(Executor)($&threaded)
    run(first)
    run(second)
}
