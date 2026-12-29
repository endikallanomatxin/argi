roles := import("../../_support/virtual_roles")

Invented := (.number: Int32)
implement roles.Lookup#(Invented) (
    .lookup = (.self: &Invented) -> (.result: roles.Outcome) {
        result = ..some &self&.number
    }
)
main := () -> () {
    provider ::= Invented(7)
    handle ::= Virtual#(roles.Lookup)(&provider)
}
