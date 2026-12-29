Guard := (.handle: Virtual#(Lookup))
implement Deinit#(Guard) (
    .deinit = (.self: $&Guard) -> () {
        _ = read(&self&.handle)
    }
)
