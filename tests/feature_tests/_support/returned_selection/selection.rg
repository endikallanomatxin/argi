Witness := (.marker: UInt8)
implement Deinit#(Witness) (
    .deinit = (.self: $&Witness) -> () {}
)

Relay#(.T: Type): Contract = (
    .relay: (.self: &T, .item: $&Int32) -> (.result: $&Int32) where {
        no_access()
        refers_to(result, item)
    }
)

Cell := (.number: Int32)
implement Relay#(Cell) (
    .relay = (.self: &Cell, .item: $&Int32) -> (.result: $&Int32) {
        result = item
    }
)

Other := (.number: Int32, .flag: Bool)
implement Relay#(Other) (
    .relay = (.self: &Other, .item: $&Int32) -> (.result: $&Int32) {
        result = forward(item)
    }
)

forward := (.item: $&Int32) -> (.result: $&Int32) { result = item }

pick := (.box: $&Cell) -> (.slot: $&Int32) { slot = $&box&.number }

choose := (.a: $&Int32, .b: $&Int32, .first: Bool) -> (.result: $&Int32) {
    if first { result = a } else { result = b }
}

apply := (.handle: Virtual#(Relay), .item: $&Int32) -> (.result: $&Int32) {
    result = relay(&handle, item)
}

write := (.slot: $&Int32) -> () { slot& = 42 }
