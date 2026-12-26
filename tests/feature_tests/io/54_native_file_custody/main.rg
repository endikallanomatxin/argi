acquire() -> (.stream: UIntNative): CFunction(.symbol = "argi_test_interrupted_input") where { no_access() }
closes() -> (.count: UIntNative): CFunction(.symbol = "argi_test_interrupted_closes") where { no_access() }

Endpoint := (.file: File)

test_file := (.ffi: $&ForeignFunctionInterface) -> (.file: File) {
    stream ::= acquire(.ffi = ffi).stream
    if stream == 0 { abort }
    file = trusted_file_from_stream(
        .ffi = ffi, .stream_address = stream, .should_close = true, .readable = true, .writable = false
    )
}

main := () -> () {
    cap ::= ForeignFunctionInterface()
    assume ffi := $&cap
    {
        file ::= test_file()
        if is_open(.self = &file).ok == false { abort }
        owner :: Endpoint = (.file = ~file)
        if closes().count != 0 { abort }
    }
    if closes().count != 1 { abort }
    {
        file ::= test_file()
        _ = close($&file)
        if is_open(.self = &file).ok { abort }
        _ = close($&file)
        if closes().count != 1 { abort }
    }
    if closes().count != 1 { abort }
    {
        file ::= test_file()
        init_stdin(.p = $&file)
        if closes().count != 1 { abort }
    }
    if closes().count != 1 { abort }
}
