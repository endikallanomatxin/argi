Role := (.item: &Int32, .gate: &Int32)
Outcome: Type = (..some &Int32, ..none)
model := (.self: &Role) -> (.result: Outcome) {
    if self&.gate& > 0 { result = ..some self&.item } else { result = ..none }
}

Lookup#(.T: Type): Contract = (
    .lookup: (.self: &T) -> (.result: Outcome) where {
        effects_like(model)
        on result ..some { depends_on(result, self) }
        on result ..none {}
    }
)
Present := (.reference: &Int32, .gate: &Int32)
Empty := (.number: Int32)
implement Lookup#(Present) (
    .item = capture(self.reference)
    .gate = capture(self.gate)
    .lookup = (.self: &Present) -> (.result: Outcome) {
        if self&.gate& > 0 { result = ..some self&.reference } else { result = ..none }
    }
)
implement Lookup#(Empty) (
    .lookup = (.self: &Empty) -> (.result: Outcome) { result = ..none }
)

read := (.handle: &Virtual#(Lookup)) -> (.value: Int32) {
    match lookup(handle) {
        ..some ref { value = ref& }
        ..none { value = 0 }
    }
}
