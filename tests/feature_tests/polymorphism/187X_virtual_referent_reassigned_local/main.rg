Forwarder#(.Participant: Type): Contract = (
    .forward : (.self: &Participant, .input: $&Int32, .other: $&Int32) -> (.value: $&Int32)
    where refers_to(value, input)
)

Cell := (.unused: Int32)

implement Forwarder#(Cell) (.forward = _impl_forward_Cell)

_impl_forward_Cell := (.self: &Cell, .input: $&Int32, .other: $&Int32) -> (.value: $&Int32) {
    alias :: $&Int32 = input
    alias = other
    value = alias
}

forward_again := (.handle: &Virtual#(Forwarder), .input: $&Int32, .other: $&Int32) -> (.value: $&Int32) {
    value = forward(handle, input, other)
}

main := () -> (.status_code: Int32 = 0) {
    cell ::= Cell(0)
    input :: Int32 = 41
    handle ::= Virtual#(Forwarder)(&cell)
    other :: Int32 = 0
    reference ::= forward_again(&handle, $&input, $&other)
    reference&= 42

    if input != 42 {
        status_code = 1
    }
}
