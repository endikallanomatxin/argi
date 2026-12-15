Item := (.number: UIntNative)
drops :: UIntNative = 0
seen :: UIntNative = 0

implement Deinit#(Item) (.deinit = (.self: $&Item) -> () {
    drops = drops + 1
    seen = seen + self&.number
})

main := () -> () {
    ffi ::= ForeignFunctionInterface()
    heap :: CAllocator = (.ffi = $&ffi)
    allocator ::= Virtual#(Allocator)($&heap)
    attempt ::= DynamicArray#(Item)(.allocator = allocator, .capacity = 1)
    match attempt {
        ..error _ { abort }
        ..ok ~owner {
            i :: UIntNative = 1
            while i <= 125 {
                item ::= Item(i)
                pushed ::= push(.allocator = allocator, .self = $&owner, .value = ~item)
                match pushed {
                    ..error _ { abort }
                    ..ok _ {}
                }
                if drops != 0 { abort }
                i = i * 5
            }
        }
    }
    if drops != 4 { abort }
    if seen != 156 { abort }
}
