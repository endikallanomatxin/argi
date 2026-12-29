Role := (.unused: Int32)
effect := (.self: $&Role, .a: $&Int32, .b: $&Int32) -> (.result: $&Int32) {
    result = a
}

Relay#(.T: Type): Contract = (
    .relay: (.self: &T, .a: $&Int32, .b: $&Int32) -> (.result: $&Int32) where {
        no_access()
        depends_on(result, a, b)
        effects_like(effect)
    }
)
First := (.flag: Bool)

implement Relay#(First) (
    .relay = (.self: &First, .a: $&Int32, .b: $&Int32) -> (.result: $&Int32) {
        result = a
    }
)
main := () -> () {
    first ::= First(false)
    handle ::= Virtual#(Relay)(&first)
}
