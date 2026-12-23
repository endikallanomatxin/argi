Reader#(.T: Type): Contract = (
    .read: (.receiver: $$&T) -> (.value: Int32) where { reads(receiver) }
)
Cell := (.value: Int32)
implement ConcurrentAlias#(Cell) ()
implement Reader#(Cell) (
    .read = (.receiver: $$&Cell) -> (.value: Int32) {
        view ::= trusted_concurrent_view(.shared = receiver)
        value = view&.value
    }
)

Other := (.prefix: Int32, .number: Int32)
implement ConcurrentAlias#(Other) ()
implement Reader#(Other) (
    .read = (.receiver: $$&Other) -> (.value: Int32) {
        view ::= trusted_concurrent_view(.shared = receiver)
        value = view&.number
    }
)

read := (.reader: &Virtual#(Reader)) -> (.value: Int32) {
    value = Reader#().read(reader).value
}

main := () -> () {
    cell ::= Cell(1)
    other ::= Other(0, 2)
    first ::= $$&cell
    second ::= $$&other
    a ::= Virtual#(Reader)(first)
    b ::= Virtual#(Reader)(second)
    if read(&a).value != 1 { abort }
    if read(&b).value != 2 { abort }
    recover_ordinary(.owner = $&other)
    if read(&a).value != 1 { abort }
}
