Owner := (.number: Int32)

implement Deinit#(Owner) (.deinit = (.self: $&Owner) -> () {})

replace := (.target: $&Owner) -> () {
    deinit(.self = target)
    target&= Owner(.number = 2)
}

forward_replace := (.destination: $&Owner) -> () {
    replace(.target = destination)
    replace(.target = destination)
}

main := () -> () {
    owner :: Owner = Owner(.number = 1)
    other :: Owner = Owner(.number = 1)
    target := $&owner
    saved := &owner.number
    disjoint := &other.number
    if saved& != 1 { abort }
    forward_replace(.destination = target)
    if disjoint& != 1 { abort }
    if target&.number != 2 { abort }
}
