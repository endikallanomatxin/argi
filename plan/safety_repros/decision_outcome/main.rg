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

claim := (.cell: $&Bool) -> (.result: (..accepted, ..declined)) {
    if cell& {
        result = ..declined
        return
    }
    cell&= true
    result = ..accepted
}

forward_claim := (.cell: $&Bool) -> (.result: (..accepted, ..declined)) {
    result = claim(.cell = cell).result
}

main := () -> () {
    if forward_decision().result != ..accepted { abort }
    cell :: Bool = false
    if forward_claim(.cell = $&cell).result != ..accepted { abort }
    if cell == false { abort }
    if forward_claim(.cell = $&cell).result != ..declined { abort }
    answer ::= choose(.ready = true)
    if answer.resident == false { abort }
    if answer.result != ..accepted { abort }
    rejected ::= choose(.ready = false)
    if rejected.resident { abort }
    if rejected.result != ..declined { abort }
}
