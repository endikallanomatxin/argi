Cell := (.value: Int32)
implement ConcurrentAlias#(Cell) ()

main := () -> () {
    cell ::= Cell(1)
    shared ::= $$&cell
    copy ::= shared
    view ::= trusted_concurrent_view(.shared = copy)
    if view&.value != 1 { abort }
    if cell.value != 1 { abort }
}
