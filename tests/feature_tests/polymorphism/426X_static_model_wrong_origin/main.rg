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
Second := (.number: UIntNative)
implement Relay#(Second) (
    .relay = (.self: &Second, .a: $&Int32, .b: $&Int32) -> (.result: $&Int32) {
        result = b
    }
)

main := () -> () {
    p ::= Second(0)
    a :: Int32 = 1
    b :: Int32 = 2
    selected ::= Relay#(Second).relay(.self = &p, .a = $&a, .b = $&b)
    if selected& != 1 { abort }
}
