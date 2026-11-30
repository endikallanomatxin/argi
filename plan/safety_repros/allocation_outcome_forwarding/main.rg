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

main := (.system: System) -> () {
    provider ::= PageAllocator(.memory = system.memory)
    first ::= unwrap_or_abort(allocate_forwarded(.provider = $&provider, .count = 1))
    deinit($&first)
    second ::= unwrap_or_abort(allocate_repacked(.provider = $&provider, .count = 1))
    deinit($&second)
}
