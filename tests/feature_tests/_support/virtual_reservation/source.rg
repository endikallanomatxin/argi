Reservation: Type = Errable#(Allocation, (..out_of_memory))
_ReservationRole := (.pages: $&Memory, .gate: &Int32)

_reservation := (.self: &_ReservationRole) -> (.result: Reservation) {
    -- Both observations must be usable on entry, including refusal.
    permission ::= self&.gate&
    result = map_pages(self&.pages, .size = 1, .alignment = 1)
}

PageSource#(.Provider: Type): Contract = (
    .backing: Region#(Provider)
    .permit: Region#(Provider)
    .reserve: (.self: &Provider) -> (.result: Reservation) where {
        reads(self.backing)
        reads(self.permit)
        effects_like(_reservation)
        on result ..ok { owns(result) depends_on(result, self.backing) }
        on result ..error {}
    }
)

Gated := (.tag: Int32, .memory: $&Memory, .key: &Int32)
implement PageSource#(Gated) (
    .pages = capture(self.memory)
    .gate = capture(self.key)
    .backing = region(self.memory)
    .permit = region(self.key)
    .reserve = (.self: &Gated) -> (.result: Reservation) {
        if self&.key& == 0 { result = ..error(.reason = ..out_of_memory) return }
        result = map_pages(self&.memory, .size = 1, .alignment = 1)
    }
)

request := (.handle: &Virtual#(PageSource)) -> (.result: Reservation) {
    result = PageSource#().reserve(.self = handle)
}
