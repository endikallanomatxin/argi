main := () -> () {
    ffi ::= ForeignFunctionInterface()
    m ::= Memory(.ffi = $&ffi)
    a ::= map_pages(.self = $&m, .size = 1, .alignment = 1)
    match a {
        ..error _ { abort }
        ..ok ~owner { deinit(.self = $&owner) }
    }
}
