Tagged := (.tag: Int32, .source: &Int32, .index: UIntNative, .enabled: &Int32)
implement Lookup#(Tagged) (
    .item = capture(self.source)
    .gate = capture(self.enabled)
    .lookup = (.self: &Tagged) -> (.result: Outcome) {
        if self&.enabled& > 0 { result = ..some self&.source } else { result = ..none }
    }
)
