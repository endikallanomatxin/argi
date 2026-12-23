ReadOnly#(.Provider: Type): Contract = (
    .apply: (.self: &Provider, .value: &Cell) -> () where { reads(value) }
)
Cell := (.value: Int32)
implement ConcurrentAlias#(Cell) ()
Provider := (.marker: Int32)
implement ReadOnly#(Provider) (
    .apply = (.self: &Provider, .value: &Cell) -> () {}
)
main := () -> () {
    provider: Provider = (.marker = 0)
    reader ::= Virtual#(ReadOnly)(&provider)
    cell ::= Cell(1)
    old ::= &cell
    shared ::= $$&cell
    ReadOnly#().apply(.self = &reader, .value = old)
}
