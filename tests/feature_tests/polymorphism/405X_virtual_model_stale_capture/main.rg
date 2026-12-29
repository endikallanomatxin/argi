roles := import("../../_support/virtual_roles")

Editor#(.Participant: Type): Contract = (
    .edit : (.self: &Participant, .target: $&Int32) -> ()
    where invalidates(target)
)

Cell := (.unused: Int32)

implement Editor#(Cell) (.edit = _impl_edit_Cell)

_impl_edit_Cell := (.self: &Cell, .target: $&Int32) -> () {
    target&= 42
}

apply_edit := (.editor: &Virtual#(Editor), .target: $&Int32) -> () {
    edit(editor, target)
}

main := () -> () {
    value :: Int32 = 7
    provider ::= roles.Present(&value, &value)
    handle ::= Virtual#(roles.Lookup)(&provider)
    cell ::= Cell(0)
    editor ::= Virtual#(Editor)(&cell)
    apply_edit(&editor, $&value)
    _ = roles.read(&handle)
}
