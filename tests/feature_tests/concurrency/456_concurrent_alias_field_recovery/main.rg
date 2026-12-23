Cell := (.value: Int32)
Pair := (.left: Cell, .right: Cell)
implement ConcurrentAlias#(Cell) ()

main := () -> () {
    pair ::= Pair(Cell(1), Cell(2))
    shared ::= $$&pair.left
    second ::= $$&pair.right
    other ::= trusted_concurrent_view(.shared = second)
    view ::= trusted_concurrent_view(.shared = shared)
    if view&.value != 1 { abort }
    recover_ordinary(.owner = $&pair.left)
    pair.left.value = 5
    if pair.left.value != 5 { abort }
    if other&.value != 2 { abort }
    recover_ordinary(.owner = $&pair.right)
}
