-- The caller supplies a vacant typed position. This external library
-- cannot name the fields, destructor or captures of its payload.
put := #(.t: Type) (.destination: $&t, .value: t) -> () {
    trusted_opaque_move#(t)(destination, ~value)
}
