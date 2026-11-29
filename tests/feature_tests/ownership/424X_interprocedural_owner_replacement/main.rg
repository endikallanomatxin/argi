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
    target := $&owner
    saved := &owner.number
    forward_replace(.destination = target)
    if saved& != 1 { abort }
}
