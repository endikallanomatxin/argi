Role := (.pages: $&Memory)
ReserveResult: Type = Errable#(Allocation, (..out_of_memory))

reservation := (.self: &Role, .permit: &Int32) -> (.result: ReserveResult) {
    -- The model checks the maximum footprint even when a provider refuses.
    requested ::= permit&
    result = map_pages(self&.pages, .size = 1, .alignment = 1)
}

PageSource#(.Provider: Type): Contract = (
    .backing: Region#(Provider)
    .reserve: (.self: &Provider, .permit: &Int32) -> (.result: ReserveResult) where {
        reads(self.backing)
        reads(permit)
        effects_like(reservation)
        on result ..ok { owns(result) depends_on(result, self.backing) }
        on result ..error {}
    }
)

implement PageSource#(PageAllocator) (
    .backing = region(self.memory)
    .reserve = (.self: &PageAllocator, .permit: &Int32) -> (.result: ReserveResult) {
        if permit& == 0 { result = ..error(.reason = ..out_of_memory) return }
        result = map_pages(self&.memory, .size = 1, .alignment = 1)
    }
)

Source := (.tag: Int32, .private: &Int32, .memory: $&Memory)
implement PageSource#(Source) (
    .pages = capture(self.memory)
    .backing = region(self.memory)
    .reserve = (.self: &Source, .permit: &Int32) -> (.result: ReserveResult) {
        if permit& != self&.tag { result = ..error(.reason = ..out_of_memory) return }
        result = map_pages(self&.memory, .size = 1, .alignment = 1)
    }
)

call := (.h: &Virtual#(PageSource), .gate: &Int32) -> (.result: ReserveResult) {
    result = PageSource#().reserve(.self = h, .permit = gate)
}

main := () -> () {
    ffi ::= ForeignFunctionInterface()
    m ::= Memory(.ffi = $&ffi)
    gate :: Int32 = 1
    p ::= Source(1, &gate, $&m)
    h ::= Virtual#(PageSource)(&p)
    page ::= PageAllocator(.memory = $&m)
    pages ::= Virtual#(PageSource)(&page)
    a ::= call(.h = &h, .gate = &gate)
    b ::= call(.h = &pages, .gate = &gate)
    gate_off :: Int32 = 0
    denied ::= call(.h = &h, .gate = &gate_off)
    match denied {
        ..error _ {}
        ..ok ~owner {
            deinit(.self = $&owner)
            abort
        }
    }

    moved :: Int32
    relocate(.source = $&gate, .destination = $&moved)
    match a {
        ..error _ { abort }
        ..ok ~owner { deinit(.self = $&owner) }
    }
    match b {
        ..error _ { abort }
        ..ok ~owner { deinit(.self = $&owner) }
    }
}
