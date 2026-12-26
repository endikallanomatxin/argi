main := () -> () {
    cap ::= ForeignFunctionInterface()
    file ::= File(.ffi = $&cap)
    copied ::= file
}
