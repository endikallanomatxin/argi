main := () -> () {
    value :: Int32 = 1
    expiry :: Int32 = 2
    other ::= $&expiry
    checked ::= restrict_reference#(.t: $&Int32)(.input = $&value, .on = &expiry)
    receipt ::= execution_begin(.storage = checked)
    trusted_execution_complete(.storage = other, .witness = ~receipt)
}
