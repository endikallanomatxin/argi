main := () -> () {
    ffi ::= ForeignFunctionInterface()
    m ::= Memory(.ffi = $&ffi)
    a ::= map_pages(.self = $&m, .size = 1, .alignment = 1)
    match a {
        ..error _ { abort }
        ..ok ~owner {
            target :: ForeignFunctionInterface
            relocate(.source = $&ffi, .destination = $&target)
            deinit(.self = $&owner)
        }
    }
}
