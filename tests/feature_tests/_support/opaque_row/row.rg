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

-- The second selection need not be the same member as the first.
visit_pair := (.owner: $&Allocation, .a: UIntNative, .b: UIntNative) -> () {
    refresh(owner, a)
    refresh(owner, b)
}

replace_item := (.owner: $&Allocation, .index: UIntNative, .fresh: Item) -> (.previous: Item) {
    previous = returned(owner, index).value
    forward(owner, index, ~fresh)
}

-- Same layout and transfer as Item, without a destructor.
View := (.counter: $&Int32, .weight: Int32)

put_view := (.owner: $&Allocation, .index: UIntNative, .value: View) -> () {
    raw ::= raw_pointer#(.t: View)(.address = owner&.data.address + index * size_of(.type = View)).raw
    destination ::= trusted_establish_allocation_slot#(.t: View)(
        .allocation = owner, .slot = raw, .anchor = owner&.anchor, .index = ..some(.value = index)
    ).reference
    trusted_opaque_move_in#(View, Allocation)(.storage = owner, .destination = destination, .source = ~value)
}

take_view := (.owner: $&Allocation, .index: UIntNative) -> (.value: View) {
    raw ::= raw_pointer#(.t: View)(.address = owner&.data.address + index * size_of(.type = View)).raw
    selected ::= trusted_establish_allocation_slot#(.t: View)(
        .allocation = owner, .slot = raw, .anchor = owner&.anchor, .index = ..some(.value = index)
    ).reference
    value = trusted_opaque_move_out#(View, Allocation)(.storage = owner, .slot = selected).result
}

-- Both exits extend the incoming population. The second owner may
-- share its counter with the first, but always carries its own token.
extend := (.owner: $&Allocation, .first: Item, .counter: $&Int32, .extra: Bool) -> () {
    put(owner, 1, ~first)
    if extra {
        second ::= Item(counter, 100)
        forward(owner, 2, ~second)
    }
}

refresh_if := (.owner: $&Allocation, .enabled: Bool) -> () {
    if enabled { refresh(owner, 0) }
}

relay_refresh := (.owner: $&Allocation, .enabled: Bool) -> () {
    refresh_if(owner, enabled)
}

drop_if := (.owner: $&Allocation, .enabled: Bool) -> () {
    if enabled {
        current ::= returned(owner, 0).value
        deinit($&current)
    }
}
