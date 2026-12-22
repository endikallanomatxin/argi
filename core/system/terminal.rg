_TerminalInitArgs := (.ffi: $&ForeignFunctionInterface)

-- Canonical endpoints do not allocate or choose a buffering policy.
-- Programs borrow these files and wrap them in readers or writers as needed.
Terminal := (
    .stdin  : File
    .stdout : File
    .stderr : File
)

_acquire_terminal := once _TerminalInitArgs -> (.result: Terminal) {
    input ::= _standard_file(.ffi = ffi, .descriptor = 0).file
    output ::= _standard_file(.ffi = ffi, .descriptor = 1).file
    errors ::= _standard_file(.ffi = ffi, .descriptor = 2).file
    result = (.stdin = input, .stdout = output, .stderr = errors)
}

TerminalInitArgs: Type = _TerminalInitArgs

implement Init#(Terminal, TerminalInitArgs) (
    .Result : Type = Terminal

    .init = _acquire_terminal
)

implement Deinit#(Terminal) (
    .deinit = (.self: $&Terminal) -> () {

        close($&self&.stdin)
        close($&self&.stdout)
        close($&self&.stderr)
    }
)

read_line_into_buffer := #(
    .ReaderType: Type: Reader#(ReaderType)
) (.buffer: $&String, .allocator: Virtual#(Allocator), .reader: $&ReaderType) -> (
    .result : Errable#(Void, (..stream_read_failed, ..invalid_utf8))
) {

    assume allocator
    assume reader

    clear(buffer)
    pending: [4]UInt8 = (0, 0, 0, 0)
    count :: UIntNative = 0
    width :: UIntNative = 0

    -- Keep caller-visible text valid between reader callbacks. Incomplete
    -- encodings stay in local byte storage until the complete scalar is checked.
    while byte_length(buffer).count + count < capacity(buffer).count {
        match Reader#().read_byte(reader) {
            ..error _ {
                clear(buffer)
                result = ..error(.reason = ..stream_read_failed)
                return
            }
            ..ok next_value {
                match next_value {
                    ..end { break }
                    ..ok byte {
                        if byte == 10 { break }
                        if count == 0 {
                            width = 0
                            if byte < 128 { width = 1 }
                            if byte >= 194 and byte <= 223 { width = 2 }
                            if byte >= 224 and byte <= 239 { width = 3 }
                            if byte >= 240 and byte <= 244 { width = 4 }
                            if width == 0 {
                                clear(buffer)
                                result = ..error(.reason = ..invalid_utf8)
                                return
                            }
                        }
                        pending[count] = byte
                        count = count + 1
                        if count == width {
                            source ::= unwrap_or_abort(
                                .value = slice(&view(&pending), .start = 0, .count = count)
                            )
                            match validate_utf8_bytes(.bytes = source) {
                                ..ok _ { _string_append_bytes(buffer, .source = source) }
                                ..error _ {
                                    clear(buffer)
                                    result = ..error(.reason = ..invalid_utf8)
                                    return
                                }
                            }
                            count = 0
                        }
                    }
                }
            }
        }
    }
    if count != 0 {
        clear(buffer)
        result = ..error(.reason = ..invalid_utf8)
        return
    }
    result = ..ok Void()
}

read_line := #(
    .ReaderType: Type: Reader#(ReaderType)
) (.allocator: Virtual#(Allocator), .reader: $&ReaderType) -> (
    .result : Errable#(ReadLine, (..stream_read_failed, ..out_of_memory, ..invalid_utf8))
) {

    assume allocator
    assume reader

    -- The result owns independent text. Lexical cleanup releases partial
    -- lines on failure; a successfully moved line belongs to the caller.
    line ::= string_with_capacity(.capacity = 16)!

    while true {
        match Reader#().read_byte(reader)! {
            ..end {
                if line._length == 0 {
                    result = ..ok ..end
                    return
                }
                break
            }
            ..ok byte {
                if byte == 10 { break }
                _string_push_byte($&line, .byte = byte)!
            }
        }
    }

    _ ::= _validate_string(.self = &line)!
    result = ..ok ..ok ~line
}

flush := #(.WriterType: Type: Writer#(WriterType)) (.writer: $&WriterType) -> (
    .result : Errable#(Void, (..stream_write_failed, ..stream_flush_failed))
) {

    assume writer

    result = Writer#().flush(.self = writer)
}

print_error := #(.WriterType: Type: Writer#(WriterType)) (
    .value: StringView, .writer: $&WriterType
) -> (.result: Errable#(Void, (..stream_write_failed, ..stream_flush_failed))) {

    assume writer

    i :: UIntNative = 0

    while i < value._length {
        wrote ::= Writer#(
        ).write_byte(
            writer, .byte = unwrap_or_abort(.value = bytes_get(.view = &value, .index = i))
        )
        match wrote {
            ..ok _ {
            }
            ..error&err {
                if is(.value = err&.reason, .variant = ..stream_write_failed) {
                    result = ..error(.reason = ..stream_write_failed)
                } else {
                    result = ..error(.reason = ..stream_flush_failed)
                }
                return
            }
        }
        i = i + 1
    }

    result = ..ok Void()
}

flush_error := #(.WriterType: Type: Writer#(WriterType)) (.writer: $&WriterType) -> (
    .result : Errable#(Void, (..stream_write_failed, ..stream_flush_failed))
) {

    assume writer

    result = Writer#().flush(.self = writer)
}

-- Rendering is selected by WriteValue, not an ordinary print overload family.
print := #(.Value: Type, .Stream: Type: WriteValue#(Stream, Value)) (
    .value: Value, .writer: $&Stream, .terminator: StringView = "\n"
) -> (.result: Errable#(Void, (..stream_write_failed, ..stream_flush_failed))) {

    write(.self = writer, .value = ~value)!
    result = write(.self = writer, .value = terminator)
}
