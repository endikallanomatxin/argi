allocate_forwarded := (.provider: $&PageAllocator, .count: UIntNative) -> (
    .result: Errable#(Allocation, (..out_of_memory))
) {
    if count == 0 {
        result = ..error(.reason = ..out_of_memory)
        return
    }
    result = allocate_bytes(.self = provider, .size = count).result
}

allocate_repacked := (.provider: $&PageAllocator, .count: UIntNative) -> (
    .result: Errable#(Allocation, (..out_of_memory))
) {
    if count == 0 {
        result = ..error(.reason = ..out_of_memory)
        return
    }
    allocated ::= allocate_bytes(.self = provider, .size = count)
    match allocated {
        ..error ~failure { result = ..error ~failure }
        ..ok ~payload { result = ..ok ~payload }
    }
}

allocate_moved := (.provider: $&PageAllocator, .count: UIntNative) -> (
    .result: Errable#(Allocation, (..out_of_memory))
) {
    allocated ::= allocate_bytes(.self = provider, .size = count).result
    result = ~allocated
}

allocation_error := () -> (.result: Errable#(Allocation, (..out_of_memory))) {
    result = ..error(.reason = ..out_of_memory)
}

forward_allocation_error := () -> (.result: Errable#(Allocation, (..out_of_memory))) {
    result = allocation_error().result
}

main := (.system: System) -> () {
    if is(.value = forward_allocation_error().result, .variant = ..ok) { abort }
    provider ::= PageAllocator(.memory = system.memory)
    forwarded_zero ::= allocate_forwarded(.provider = $&provider, .count = 0)
    if is(.value = forwarded_zero, .variant = ..ok) { abort }
    repacked_zero ::= allocate_repacked(.provider = $&provider, .count = 0)
    if is(.value = repacked_zero, .variant = ..ok) { abort }
    first ::= unwrap_or_abort(allocate_forwarded(.provider = $&provider, .count = 1))
    deinit($&first)
    second ::= unwrap_or_abort(allocate_repacked(.provider = $&provider, .count = 1))
    deinit($&second)
    third ::= unwrap_or_abort(allocate_moved(.provider = $&provider, .count = 1))
    deinit($&third)
}
