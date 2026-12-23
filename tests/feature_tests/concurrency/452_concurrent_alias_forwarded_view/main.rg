Cell := (.value: Int32)
implement ConcurrentAlias#(Cell) ()

read := (.view: &Cell) -> (.value: Int32) { value = view&.value }
observe := (.shared: $$&Cell) -> (.value: Int32) {
    view ::= trusted_concurrent_view(.shared = shared)
    value = read(view).value
}

relay := (.handle: $$&Cell) -> (.value: Int32) { value = observe(handle).value }

main := () -> () {
    cell ::= Cell(1)
    shared ::= $$&cell
    copy ::= shared
    if relay(copy).value != 1 { abort }
    recover_ordinary(.owner = $&cell)
    if cell.value != 1 { abort }
}
