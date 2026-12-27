Relay#(.T: Type): Contract = (
    .relay: (.self: &T, .item: $&Int32) -> (.result: $&Int32) where {
        no_access()
        refers_to(result, item)
    }
)
Cell := (.number: Int32)
implement Relay#(Cell) (
    .relay = (.self: &Cell, .item: $&Int32) -> (.result: $&Int32) {
        if self&.number == 0 { abort }
        result = item
    }
)

main := () -> () {
    cell ::= Cell(1)
    handle ::= Virtual#(Relay)(&cell)
}
