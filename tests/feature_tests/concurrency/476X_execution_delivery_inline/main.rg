write := (.value: $&Int32) -> () { value& = 42 }

main := () -> () {
    ffi ::= ForeignFunctionInterface()
    provider ::= InlineExecutor(.ffi = $&ffi)
    assume executor ::= Virtual#(Executor)($&provider)
    value :: Int32 = 1
    pending ::= unwrap_or_abort(.value = async#(write)(.args = (.value = $&value)))
    -- The provider finished synchronously. The contract still owns the loan.
    value = 2
}
