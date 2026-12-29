Role := (.item: &Int32)
model := (.self: &Role) -> (.result: &Int32) { result = self&.item }
Lookup#(.T: Type): Contract = (
    .lookup: (.self: &T) -> (.result: &Int32) where {
        effects_like(model)
        depends_on(result, self)
    }
)
-- An unused reference is still a distinct role, even if the body never reads it.
Wrong := (.unused: &Int32, .tag: Int32, .source: &Int32)
implement Lookup#(Wrong) (
    .lookup = (.self: &Wrong) -> (.result: &Int32) { result = self&.source }
)
main := () -> () {
    value :: Int32 = 7
    gate :: Int32 = 1
    provider ::= Wrong(&value, 0, &gate)
    handle ::= Virtual#(Lookup)(&provider)
}
