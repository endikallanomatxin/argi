Pair := (.first: Virtual#(Lookup), .second: Virtual#(Lookup))
both := (.p: &Pair) -> (.total: Int32) {
    total = read(&p&.first) + read(&p&.second)
}
forward := (.p: &Pair) -> (.total: Int32) { total = both(p) }
