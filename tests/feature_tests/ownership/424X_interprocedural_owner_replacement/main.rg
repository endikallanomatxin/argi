Owner := (.number: Int32)

implement Deinit#(Owner) (.deinit = (.self: $&Owner) -> () {})

replace := (.target: $&Owner) -> () {
    deinit(.self = target)
    target&= Owner(.number = 2)
}

main := () -> () {
    owner :: Owner = Owner(.number = 1)
    target := $&owner
    saved := &owner.number
    replace(.target = target)
    if saved& != 1 { abort }
}
