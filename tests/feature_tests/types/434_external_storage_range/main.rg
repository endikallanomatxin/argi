pair := import("../../_support/range_owner")

main := () -> (.status_code: Int32 = 0) {
    ffi ::= ForeignFunctionInterface()
    attempt ::= pair.create(.left = 13, .right = 29, .ffi = $&ffi)
    match attempt {
        ..error _ { abort }
        ..ok ~values {
            a ::= pair.get(&values, .index = 0).item
            b ::= pair.get(&values, .index = 1).item
            if a& + b& != 42 { abort }
        }
    }
    if pair.recovered() != 42 { abort }
}
