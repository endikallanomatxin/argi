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
        result = a
    }
)

use := (.handle: &Virtual#(Relay), .a: $&Int32, .b: $&Int32) -> () {
    item ::= relay(handle, a, b)
    item& = 7
}

main := () -> () {
    first ::= First(true)
    second ::= Second(1)
    x ::= Virtual#(Relay)(&first)
    y ::= Virtual#(Relay)(&second)
    a :: Int32 = 1
    b :: Int32 = 2
    use(&x, $&a, $&b)
    use(&y, $&b, $&a)
    if a != 7 { abort }
    if b != 7 { abort }
}
