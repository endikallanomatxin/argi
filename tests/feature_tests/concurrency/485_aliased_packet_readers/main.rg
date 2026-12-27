Witness := (.marker: UInt8)
implement Deinit#(Witness) (
    .deinit = (.self: $&Witness) -> () {}
)

read := (.left: &Int32, .right: &Int32) -> (.result: Int32) {
    result = left& + right&
}

main := () -> () {
    ffi ::= ForeignFunctionInterface()
    provider ::= ThreadedExecutor(.ffi = $&ffi)
    assume executor ::= Virtual#(Executor)($&provider)
    value :: Int32 = 21
    first :: Witness = (.marker = 0)
    second :: Witness = (.marker = 1)
    left ::= restrict_reference#(.t: &Int32)(.input = &value, .on = &first)
    right ::= restrict_reference#(.t: &Int32)(.input = &value, .on = &second)
    other ::= unwrap_or_abort(.value = async#(read)(.args = (.left = &value, .right = &value)))
    pending ::= unwrap_or_abort(.value = async#(read)(.args = (.left = left, .right = right)))
    if value != 21 { abort }
    if unwrap_or_abort(await($&pending)) != 42 { abort }
    deinit(.self = $&first)
    deinit(.self = $&second)
    if unwrap_or_abort(await($&other)) != 42 { abort }
    value = 7
    if value != 7 { abort }
}
