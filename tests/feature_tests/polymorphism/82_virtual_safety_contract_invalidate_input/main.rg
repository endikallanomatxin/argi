Editor#(.Participant: Type): Contract = (
    .edit : (.self: &Participant, .target: $&Int32, .other: $&Int32) -> ()
    where invalidates(target, other)
)

Cell := (.unused: Int32)

implement Editor#(Cell) (.edit = _impl_edit_Cell)

_impl_edit_Cell := (.self: &Cell, .target: $&Int32, .other: $&Int32) -> () {
    target&= 42
    other&= 43
}

apply_edit := (.editor: &Virtual#(Editor), .target: $&Int32, .other: $&Int32) -> () {
    target_ref := target
    edit(editor, target_ref, other)
}

main := () -> (.status_code: Int32 = 0) {
    cell ::= Cell(0)
    target :: Int32 = 41
    other :: Int32 = 0
    editor ::= Virtual#(Editor)(&cell)
    apply_edit(&editor, $&target, $&other)

    if target != 42 or other != 43 {
        status_code = 1
    }
}
