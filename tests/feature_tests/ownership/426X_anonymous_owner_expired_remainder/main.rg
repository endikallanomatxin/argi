Owner := (.number: Int32, .borrow: &Int32)

implement Deinit#(Owner) (
    .deinit = (.self: $&Owner) -> () {
        self&.number = self&.borrow&
    }
)

create := (.p: &Int32) -> (.owner: Owner) { owner = (.number = 0, .borrow = p) }

pick := (.left: Owner, .right: Owner, .first: Bool) -> (.result: Owner) {
    a ::= ~left
    b ::= ~right
    if first { result = ~a } else { result = ~b }
}

retire := (.source: $&Int32, .target: $&Int32) -> (.first: Bool) {
    relocate(.source = source, .destination = target)
    first = true
}

main := () -> () {
    p :: Int32 = 42
    q :: Int32 = 9
    target :: Int32

    -- The returned owner is live. Cleanup of the other input reads q.
    selected := pick(create(&p), create(&q), retire($&q, $&target))
}
