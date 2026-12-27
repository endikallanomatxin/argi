row := import("../opaque_row")

Relay#(.T: Type): Contract = (
    .relay: (.self: &T, .item: row.Item) -> (.result: row.Item) where {
        transfers(result, item)
        no_access()
    }
)
Cell := (.number: Int32)
implement Relay#(Cell) (
    .relay = (.self: &Cell, .item: row.Item) -> (.result: row.Item) {
        result = ~item
    }
)
Other := (.number: Int32, .flag: Bool)
implement Relay#(Other) (
    .relay = (.self: &Other, .item: row.Item) -> (.result: row.Item) {
        result = ~item
    }
)

apply := (.handle: Virtual#(Relay), .item: row.Item) -> (.result: row.Item) {
    result = relay(&handle, ~item)
}

write := (.counter: $&Int32) -> () { counter& = 42 }
finish := (.work: Future#(Void)) -> () { current ::= ~work }
