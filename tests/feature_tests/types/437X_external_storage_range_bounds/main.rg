pair := import("../../_support/range_owner")

main := () -> (.status_code: Int32 = 0) {
    ffi ::= ForeignFunctionInterface()
    attempt ::= pair.create(.left = 13, .right = 29, .ffi = $&ffi)
    match attempt {
        ..error _ { return }
        ..ok ~values {
            -- The third slot fits in the reservation but lies outside the grant.
            pair.get(&values, .index = 2)
        }
    }
}
