write := (.value: $&Int32) -> () { value& = 42 }
finish := (.work: Future#(Void)) -> () { current ::= ~work }

main := () -> () {
    ffi ::= ForeignFunctionInterface()
    provider ::= ThreadedExecutor(.ffi = $&ffi)
    assume executor ::= Virtual#(Executor)($&provider)
    value :: Int32 = 1
    other :: Int32 = 2
    before ::= &value
    first ::= unwrap_or_abort(.value = async#(write)(.args = (.value = $&value)))
    second ::= unwrap_or_abort(.value = async#(write)(.args = (.value = $&other)))
    finish(.work = ~second)
    if other != 42 { abort }
    finish(.work = ~first)
    if before& != 42 { abort }
}
