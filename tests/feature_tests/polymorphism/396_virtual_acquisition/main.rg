sources := import ("../../_support/heap_sources")

read := (.p: &UIntNative) -> (.n: UIntNative) { n = p& }
forward := (.p: &UIntNative) -> (.n: UIntNative) { n = read(.p = p) }

main := () -> (.status_code: Int32 = 0) {
    ffi ::= ForeignFunctionInterface()
    first ::= sources.Plain(0)
    provider ::= sources.Limited(false, 0)
    heap ::= sources.plain_heap($&first, $&ffi)
    other ::= sources.limited_heap($&provider, $&ffi)
    allocator ::= Virtual#(Allocator)($&heap)
    limited ::= Virtual#(Allocator)($&other)
    attempt ::= DynamicArray#(UIntNative)(.allocator = allocator, .capacity = 1)
    match attempt {
        ..error _ { abort }
        ..ok ~owner {
            match push($&owner, .value = 1, .allocator = allocator) {
                ..error _ { abort }
                ..ok _ {}
            }
            match get_reference(&owner, .index = 0) {
                ..error _ { abort }
                ..ok saved {
                    match ensure_capacity(.self = $&owner, .capacity = 1000, .allocator = limited) {
                        ..ok _ { abort }
                        ..error _ {
                            if provider.calls != 1 { abort }
                            if forward(.p = saved) != 1 { abort }
                            provider.enabled = true
                            match ensure_capacity(.self = $&owner, .capacity = 1000, .allocator = limited) {
                                ..error _ { abort }
                                ..ok _ {
                                    if provider.calls != 2 or first.calls != 1 { abort }
                                    match get_reference(&owner, .index = 0) {
                                        ..error _ { abort }
                                        ..ok current { if forward(.p = current) != 1 { abort } }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}
