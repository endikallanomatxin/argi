main := () -> () {
    ffi ::= ForeignFunctionInterface()
    network ::= Network(.ffi = $&ffi)
}
