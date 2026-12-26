main := () -> () {
    cap ::= ForeignFunctionInterface()
    file ::= File(.ffi = $&cap)
    file._stream_address = 3
}
