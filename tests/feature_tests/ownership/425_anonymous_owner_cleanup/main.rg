Owner := (.counter: $&Int32)

implement Deinit#(Owner) (
    .deinit = (.self: $&Owner) -> () {
        self&.counter& = self&.counter& + 1
    }
)

create := (.counter: $&Int32) -> (.owner: Owner) { owner = (.counter = counter) }
forward := (.owner: Owner) -> (.result: Owner) { result = ~owner }

pick := (.left: Owner, .right: Owner, .first: Bool) -> (.result: Owner) {
    a ::= ~left
    b ::= ~right
    if first { result = ~a } else { result = ~b }
}

main := () -> (.status_code: Int32 = 0) {
    p :: Int32 = 0
    q :: Int32 = 0

    selected ::= forward(pick(create($&p), create($&q), false))
    if p != 1 { abort }
    if q != 0 { abort }
    deinit(.self = $&selected)
    if p != 1 { abort }
    if q != 1 { abort }

    -- The captures alias, but the two owners still need separate cleanup.
    other ::= forward(pick(create($&p), create($&p), true))
    if p != 2 { abort }
    deinit(.self = $&other)
    if p != 3 { abort }
}
