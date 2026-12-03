Mover#(.Participant: Type): Contract = (
    .transfer : (.self: &Participant, .source: $&Resource, .destination: $&Resource) -> ()
    where relocates(destination, source)
)

Manager := (.unused: Int32)

implement Mover#(Manager) (.transfer = _impl_transfer_Manager)

Resource := (.value: Int32)

implement Deinit#(Resource) (
    .deinit = (.self: $&Resource) -> () {
        drops = drops + 1
    }
)

drops :: Int32 = 0

relocate_helper := (.destination: $&Resource, .source: $&Resource) -> () {
    while false {
        abort
    }
    if true {
        while true {
            relocate(source, destination)
            break
        }
        return
    } else {
        abort
    }
}

_impl_transfer_Manager := (.self: &Manager, .source: $&Resource, .destination: $&Resource) -> () {
    relocate_helper(destination, source)
}

transfer_owned := (.mover: &Virtual#(Mover), .source: $&Resource, .destination: $&Resource) -> (
) {
    transfer(mover, source, destination)
}

relocate_pair := (.first: $&Resource, .second: $&Resource, .left: $&Resource, .right: $&Resource) -> () {
    first_ref := first
    forwarded_ref := first_ref
    relocate_helper(left, forwarded_ref)
    {
        second_ref := second
        relocate_helper(right, second_ref)
    }
}

forward_pair := (.unused: $&Manager, .first: $&Resource, .second: $&Resource, .left: $&Resource, .right: $&Resource) -> () {
    relocate_pair(first, second, left, right)
}

main := () -> (.status_code: Int32 = 0) {
    manager ::= Manager(0)
    mover ::= Virtual#(Mover)(&manager)

    if true {
        source ::= Resource(42)
        destination ::= Resource(0)
        deinit($&destination)
        transfer_owned(&mover, $&source, $&destination)
        if destination.value != 42 { status_code = 2 }
    }
    if true {
        first ::= Resource(1)
        second ::= Resource(2)
        left ::= Resource(0)
        right ::= Resource(0)
        deinit($&left)
        deinit($&right)
        forward_pair($&manager, $&first, $&second, $&left, $&right)
        if left.value != 1 { status_code = 3 }
        if right.value != 2 { status_code = 4 }
    }
    if drops != 6 { status_code = 1 }
}
