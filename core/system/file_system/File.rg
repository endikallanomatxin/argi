_FileInitArgs := (.ffi: $&ForeignFunctionInterface)

FileOpenMode: Type = (
    ..read
    ..write
    ..append
)

implement ImplicitlyCopyable#(FileOpenMode) ()

..file_open_failed

File := (
    ._ffi            : $&ForeignFunctionInterface
    ._stream_address : UIntNative                 = 0
    ._should_close   : Bool                       = false
    ._readable       : Bool                       = false
    ._writable       : Bool                       = false
)

_init_file := _FileInitArgs -> (.result: File) {
    result = (._ffi = ffi, ._stream_address = 0, ._should_close = false)
}

FileInitArgs: Type = _FileInitArgs

implement Init#(File, FileInitArgs) (
    .Result : Type = File

    .init = _init_file
)

-- The caller vouches for the stream's lifetime and access mode. Buffers
-- and hooks (including flush on close) may not access Argi storage.
-- Passing should_close transfers the sole right to close this stream.
trusted_file_from_stream := (
    .ffi            : $&ForeignFunctionInterface,
    .stream_address : UIntNative,
    .should_close   : Bool,
    .readable       : Bool,
    .writable       : Bool
) -> (.result: File) {
    result = (
        ._ffi            = ffi
        ._stream_address = stream_address
        ._should_close   = should_close
        ._readable       = readable
        ._writable       = writable
    )
}

_is_open_File := (.self: &File) -> (.ok: Bool) {
    ok = self&._stream_address != 0
}

file_open_mode_c_string := (.mode: FileOpenMode) -> (.text: &CChar) {
    if is(.value = mode, .variant = ..read) {
        text = "rb"
        return
    }

    if is(.value = mode, .variant = ..write) {
        text = "wb"
        return
    }

    text = "ab"
}

_file_stream_pointer := (.self: &File) -> (.stream: &Any) {
    raw ::= raw_pointer#(.t: Any)(.address = self&._stream_address)
    mutable_stream ::= trusted_establish_inherited_reference#(.t: Any)(
        .raw = raw, .root = erase_reference#(.t: File)(.base = self).reference
    )
    stream = read_reference#(.t: Any)(.base = mutable_stream)
}

open := (.p: $&File, .ffi: $&ForeignFunctionInterface, .path: &CChar, .mode: FileOpenMode) -> (
    .result : Errable#(Bool, (..file_open_failed))
) {

    mode_text ::= file_open_mode_c_string(.mode = mode)
    opened: &Any = fopen(.path = path, .mode = mode_text, .ffi = ffi)
    -- The File retains its original FFI loan across native replacements.
    _ = _close_File(.self = p)
    p&._stream_address = opened | convert#(.to: UIntNative)(_)
    p&._should_close = p&._stream_address != 0
    p&._readable = is(.value = mode, .variant = ..read)
    p&._writable = is(.value = mode, .variant = ..read) == false

    if p&._stream_address == 0 {
        result = ..error(.reason = ..file_open_failed)
        return
    }

    result = ..ok true
}

-- The descriptor selects a CRT stream without accessing Argi storage.
-- Windows also configures process I/O, so this import is not isolated.
_standard_stream(.descriptor: Int32) -> (.stream: UIntNative): CFunction(
    .symbol = "_argi_standard_stream"
) where { no_access() }

_file_write_byte(.stream: UIntNative, .byte: UInt8) -> (.status: Int32): CFunction(
    .symbol = "_argi_file_write_byte"
)

_file_flush(.stream: UIntNative) -> (.status: Int32): CFunction(
    .symbol = "_argi_file_flush"
)

-- Only an owned native FILE reaches fclose. Its I/O and release
-- require FFI permission but cannot touch an Argi buffer or callback.
_file_close(.stream: UIntNative) -> (.status: Int32): CFunction(
    .symbol = "_argi_file_close"
) where { no_access() }

-- Acquire the native handle before publishing any part of the File.
_standard_file := (.ffi: $&ForeignFunctionInterface, .descriptor: Int32) -> (.file: File) {
    stream ::= _standard_stream(.descriptor = descriptor, .ffi = ffi)
    file = trusted_file_from_stream(
        .ffi = ffi, .stream_address = stream, .should_close = false,
        .readable = descriptor == 0, .writable = descriptor != 0
    )
}

_init_standard_file := (.p: $&File, .ffi: $&ForeignFunctionInterface, .descriptor: Int32) -> () {
    stream ::= _standard_stream(.descriptor = descriptor, .ffi = ffi)
    _ = _close_File(.self = p)
    p&._stream_address = stream
    p&._should_close = false
    p&._readable = descriptor == 0
    p&._writable = descriptor != 0
}

init_stdin := (.p: $&File, .ffi: $&ForeignFunctionInterface) -> () {
    _init_standard_file(.p = p, .ffi = ffi, .descriptor = 0)
}

init_stdout := (.p: $&File, .ffi: $&ForeignFunctionInterface) -> () {
    _init_standard_file(.p = p, .ffi = ffi, .descriptor = 1)
}

init_stderr := (.p: $&File, .ffi: $&ForeignFunctionInterface) -> () {
    _init_standard_file(.p = p, .ffi = ffi, .descriptor = 2)
}

_close_File := (.self: $&File) -> (.result: Errable#(Void, (..stream_close_failed))) {

    assume ffi := self&._ffi

    if self&._stream_address == 0 {
        result = ..ok Void()
        return
    }

    close_failed ::= false

    if self&._should_close {
        close_status ::= _file_close(.stream = self&._stream_address).status
        close_failed = close_status != 0
    }

    self&._stream_address = 0
    self&._should_close = false
    self&._readable = false
    self&._writable = false

    if close_failed {
        result = ..error(.reason = ..stream_close_failed)
        return
    }

    result = ..ok Void()
}

implement Deinit#(File) (
    .deinit = (.self: $&File) -> () { _ = _close_File(.self = self) }
)

implement Reader#(File) (
    .read_byte = (.self: $&File) -> (.result: Errable#(ReadByte, (..stream_read_failed))) {

        assume ffi := self&._ffi

        if self&._stream_address == 0 or self&._readable == false {
            result = ..error(.reason = ..stream_read_failed)
            return
        }

        byte :: UInt8 = 0
        byte_view ::= single_mutable_array_view#(.t: UInt8)(.data = $&byte)
        read_count ::= fread_into(
            .buffer = byte_view, .stream = _file_stream_pointer(self).stream
        ).count

        if read_count == 0 {
            stream ::= _file_stream_pointer(self).stream
            if ferror(.stream = stream).status != 0 {
                result = ..error(.reason = ..stream_read_failed)
                return
            }

            if feof(.stream = stream).status != 0 {
                result = ..ok ..end
                return
            }

            result = ..error(.reason = ..stream_read_failed)
            return
        }

        result = ..ok ..ok byte
    }
)

_read_file := (.self: $&File, .buffer: MutableArrayView#(.t: UInt8)) -> (
    .result : Errable#(UIntNative, (..stream_read_failed))
) {

    assume ffi := self&._ffi

    if self&._stream_address == 0 or self&._readable == false {
        result = ..error(.reason = ..stream_read_failed)
        return
    }

    stream ::= _file_stream_pointer(self).stream
    read_count ::= fread_into(.buffer = buffer, .stream = stream).count

    if read_count < length(&buffer).count {
        if ferror(.stream = stream).status != 0 {
            result = ..error(.reason = ..stream_read_failed)
            return
        }
    }

    result = ..ok read_count
}

_file_write_block := (.self: $&File, .buffer: ArrayView#(.t: UInt8)) -> (
    .result : Errable#(UIntNative, (..stream_write_failed, ..stream_flush_failed))
) {

    assume ffi := self&._ffi

    if self&._stream_address == 0 or self&._writable == false {
        result = ..error(.reason = ..stream_write_failed)
        return
    }

    stream ::= _file_stream_pointer(self).stream
    wrote ::= fwrite_from(.buffer = buffer, .stream = stream).count

    if wrote < length(&buffer).count {
        if ferror(.stream = stream).status != 0 {
            result = ..error(.reason = ..stream_write_failed)
            return
        }
    }

    result = ..ok wrote
}

_file_write := (.self: $&File, .value: MutableArrayView#(.t: UInt8)) -> (
    .result : Errable#(UIntNative, (..stream_write_failed, ..stream_flush_failed))
) {

    result = _file_write_block(self, .buffer = as_readonly(&value).view)
}

implement WriteValue#(File, MutableArrayView#(.t: UInt8)) (
    .Result      : Type = Errable#(UIntNative, (..stream_write_failed, ..stream_flush_failed))
    .write_value = _file_write
)

implement BlockWriter#(File) (
    .write_block = _file_write_block
)

implement Writer#(File) (
    .flush = (.self: $&File) -> (
        .result : Errable#(Void, (..stream_write_failed, ..stream_flush_failed))
    ) {

        assume ffi := self&._ffi

        if self&._stream_address == 0 {
            result = ..error(.reason = ..stream_flush_failed)
            return
        }

        if _file_flush(.stream = self&._stream_address).status != 0 {
            result = ..error(.reason = ..stream_flush_failed)
            return
        }

        result = ..ok Void()
    }

    .write_byte = (.self: $&File, .byte: UInt8) -> (
        .result : Errable#(Void, (..stream_write_failed, ..stream_flush_failed))
    ) {

        assume ffi := self&._ffi

        if self&._stream_address == 0 or self&._writable == false {
            result = ..error(.reason = ..stream_write_failed)
            return
        }

        if _file_write_byte(.stream = self&._stream_address, .byte = byte).status != 0 {
            result = ..error(.reason = ..stream_write_failed)
            return
        }

        result = ..ok Void()
    }
)

implement Closeable#(File) (
    .Result         : Type = Errable#(Void, (..stream_close_failed))
    .close_resource = _close_File
)

implement OpenState#(File) (.check_open = _is_open_File)

implement BufferReading#(File) (
    .Result : Type = Errable#(UIntNative, (..stream_read_failed))
    .read   = _read_file
)
