Role := (.unused: Int32)
effect := (.self: &Role, .a: $&Int32, .b: $&Int32) -> (.result: $&Int32) {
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
Second := (.number: UIntNative)
implement Relay#(First) (
    .relay = (.self: &First, .a: $&Int32, .b: $&Int32) -> (.result: $&Int32) {
        result = a
    }
)
implement Relay#(Second) (
    .relay = (.self: &Second, .a: $&Int32, .b: $&Int32) -> (.result: $&Int32) {
        result = b
    }
)

main := () -> () {
    second ::= Second(1)
    handle ::= Virtual#(Relay)(&second)
}
