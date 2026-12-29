Role := (.id: Int32)
bound := (.self: &Role, .item: &Int32) -> () {}

Sink#(.T: Type): Contract = (
    .run: (.self: &T, .item: &Int32) -> () where {
        effects_like(bound)
    }
)
Consumer := (.value: Int32)
implement Sink#(Consumer) (
    .run = (.self: &Consumer, .item: &Int32) -> () {
        copy ::= item&
    }
)
main := () -> () {
    consumer ::= Consumer(0)
    handle ::= Virtual#(Sink)(&consumer)
}
