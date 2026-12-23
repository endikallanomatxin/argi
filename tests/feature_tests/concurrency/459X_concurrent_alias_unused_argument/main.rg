Cell := (.value: Int32)
Pair := (.left: Cell, .right: Cell)
implement ConcurrentAlias#(Cell) ()

ignore := (.value: &Cell) -> () {}
main := () -> () {
    pair ::= Pair(Cell(1), Cell(2))
    shared ::= $$&pair.left
    ignore(&pair.left)
}
