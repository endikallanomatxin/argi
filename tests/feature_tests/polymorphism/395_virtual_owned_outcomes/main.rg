Item := (.number: Int32)
drops :: Int32 = 0
implement Deinit#(Item) (
    .deinit = (.self: $&Item) -> () { drops = drops * 10 + self&.number }
)
Outcome: Type = (..some Item, ..none)

Maker#(.T: Type): Contract = (
    .make: (.self: &T, .enabled: Bool) -> (.result: Outcome) where {
        reads(self)
        on result ..some { owns(result) }
        on result ..none {}
    }
)

First := (.number: Int32)
implement Maker#(First) (
    .make = (.self: &First, .enabled: Bool) -> (.result: Outcome) {
        if enabled {
            item ::= Item(self&.number)
            result = ..some ~item
        } else { result = ..none }
    }
)

Second := (.padding: Bool, .number: Int32)
implement Maker#(Second) (
    .make = (.self: &Second, .enabled: Bool) -> (.result: Outcome) {
        if enabled {
            item ::= Item(self&.number)
            result = ..some ~item
        } else { result = ..none }
    }
)

forward := (.handle: &Virtual#(Maker), .enabled: Bool) -> (.result: Outcome) {
    result = make(handle, enabled)
}

use := (.handle: &Virtual#(Maker), .enabled: Bool) -> () {
    outcome ::= forward(handle, enabled)
    match outcome {
        ..some ~item {
            if enabled == false { abort }
        }
        ..none { if enabled { abort } }
    }
}
main := () -> () {
    first ::= First(3)
    a := Virtual#(Maker)(&first)
    second ::= Second(false, 7)
    b := Virtual#(Maker)(&second)
    use(&a, true)
    use(&b, false)
    if drops != 3 { abort }
    use(&b, true)
    use(&a, false)
    if drops != 37 { abort }

    left ::= forward(&a, true)
    absent ::= forward(&a, false)
    right ::= forward(&b, true)
    match right {
        ..some ~item {}
        ..none { abort }
    }
    match absent {
        ..some ~item { abort }
        ..none {}
    }
    if drops != 377 { abort }
    match left {
        ..some ~item {}
        ..none { abort }
    }
    if drops != 3773 { abort }
}
