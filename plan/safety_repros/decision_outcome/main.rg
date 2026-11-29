choose := (.ready: Bool) -> (.result: (..accepted, ..declined), .resident: Bool) {
    if ready {
        resident = true
        result = ..accepted
        return
    }
    resident = false
    result = ..declined
}

decision := () -> (.result: (..accepted, ..declined)) {
    result = ..accepted
}

forward_decision := () -> (.result: (..accepted, ..declined)) {
    result = decision().result
}

main := () -> () {
    if forward_decision().result != ..accepted { abort }
    answer ::= choose(.ready = true)
    if answer.resident == false { abort }
    if answer.result != ..accepted { abort }
    rejected ::= choose(.ready = false)
    if rejected.resident { abort }
    if rejected.result != ..declined { abort }
}
