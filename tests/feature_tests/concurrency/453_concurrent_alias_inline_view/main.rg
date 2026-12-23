Cell := (.value: Int32)
implement ConcurrentAlias#(Cell) ()

main := () -> () {
    cell ::= Cell(1)
    index :: Int32 = 0
    while index < 8 {
        shared ::= $$&cell
        copy ::= shared
        view ::= trusted_concurrent_view(.shared = copy)
        if view&.value != 1 { abort }
        recover_ordinary(.owner = $&cell)
        if cell.value != 1 { abort }
        index = index + 1
    }
}
