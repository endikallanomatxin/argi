-- An external module supplies the occupancy and index protocol.
-- The two wrappers deliberately cross an extra function boundary.
Item := (.counter: $&Int32, .weight: Int32)
implement Deinit#(Item) (
    .deinit = (.self: $&Item) -> () {
        self&.counter& = self&.counter& + self&.weight
    }
)

put := (.owner: $&Allocation, .index: UIntNative, .value: Item) -> () {
    raw ::= raw_pointer#(.t: Item)(.address = owner&.data.address + index * size_of(.type = Item)).raw
    destination ::= trusted_establish_allocation_slot#(.t: Item)(
        .allocation = owner, .slot = raw, .anchor = owner&.anchor, .index = ..some(.value = index)
    ).reference
    trusted_opaque_move_in#(Item, Allocation)(.storage = owner, .destination = destination, .source = ~value)
}

take := (.owner: $&Allocation, .index: UIntNative) -> (.value: Item) {
    raw ::= raw_pointer#(.t: Item)(.address = owner&.data.address + index * size_of(.type = Item)).raw
    selected ::= trusted_establish_allocation_slot#(.t: Item)(
        .allocation = owner, .slot = raw, .anchor = owner&.anchor, .index = ..some(.value = index)
    ).reference
    value = trusted_opaque_move_out#(Item, Allocation)(.storage = owner, .slot = selected).result
}

forward := (.owner: $&Allocation, .index: UIntNative, .value: Item) -> () {
    put(owner, index, ~value)
}

returned := (.owner: $&Allocation, .index: UIntNative) -> (.value: Item) {
    value = take(owner, index).value
}

refresh := (.owner: $&Allocation, .index: UIntNative) -> () {
    current ::= returned(owner, index).value
    forward(owner, index, ~current)
}

replace_item := (.owner: $&Allocation, .index: UIntNative, .fresh: Item) -> (.previous: Item) {
    previous = returned(owner, index).value
    forward(owner, index, ~fresh)
}
