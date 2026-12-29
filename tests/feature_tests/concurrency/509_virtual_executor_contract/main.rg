double := (.n: Int32) -> (.value: Int32) { value = n + n }

run := (.selected: Virtual#(Executor)) -> () {
    assume executor ::= selected
    future ::= unwrap_or_abort(.value = async#(double)(.args = (.n = 21)))
    if unwrap_or_abort(.value = await($&future)) != 42 { abort }
}

main := () -> () {
    ffi ::= ForeignFunctionInterface()
    threaded ::= ThreadedExecutor(.ffi = $&ffi)
    inline_provider ::= InlineExecutor(.ffi = $&ffi)
    first ::= Virtual#(Executor)($&threaded)
    second ::= Virtual#(Executor)($&inline_provider)
    run(first)
    run(second)
}
