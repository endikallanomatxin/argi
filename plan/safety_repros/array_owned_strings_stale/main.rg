make_text := (.byte: UInt8, .allocator: Virtual#(Allocator)) -> (.text: String) {
    value ::= unwrap_or_abort(String(.length = 1, .allocator = allocator))
    unwrap_or_abort(set_ascii($&value, .index = 0, .byte = byte))
    text = ~value
}

main := (.system: System) -> () {
    provider ::= GeneralPurposeAllocator(system.page_allocator)
    assume allocator ::= Virtual#(Allocator)($&provider)
    array ::= unwrap_or_abort(DynamicArray#(String)(.capacity = 1))
    first ::= make_text(.byte = 65).text
    unwrap_or_abort(push($&array, .value = ~first))
    selected ::= unwrap_or_abort(get_reference(&array, .index = 0))
    second ::= make_text(.byte = 66).text
    unwrap_or_abort(push($&array, .value = ~second))
    if unwrap_or_abort(bytes_get(.view = selected, .index = 0)) != 65 { abort }
    deinit($&array)
    if has_live_allocations(&provider).has_live { abort }
}
