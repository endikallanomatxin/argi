-- Private order, an unrelated loan and two interchangeable types.
Reordered := (.key: &Int32, .unused: &Int32, .source: &Int32)
implement Lookup#(Reordered) (
    .item = capture(self.source)
    .gate = capture(self.key)
    .lookup = (.self: &Reordered) -> (.result: Outcome) {
        if self&.key& > 0 { result = ..some self&.source } else { result = ..none }
    }
)
