Cell := (.value: Int32)
implement ConcurrentAlias#(Cell) ()

main := () -> () {
    cell ::= Cell(1)
    shared ::= $$&cell
    copy ::= shared
    view ::= trusted_concurrent_view(.shared = copy)
    recover_ordinary(.owner = $&cell)
    again ::= $$&cell
    fresh ::= trusted_concurrent_view(.shared = again)
    if fresh&.value != 1 { abort }
    if view&.value != 1 { abort }
}
