Refusing := (.unused: Bool)
implement Executor#(Refusing) (
    .state = region(self)
    .submit = (.self: $&Refusing, .request: TaskRequest) -> (
        .result: Errable#(TaskReceipt, (..task_start_failed))
    ) {
        pending ::= ~request
        result = ..error(.reason = ..task_start_failed)
    }
)
write := (.value: $&Int32) -> () { value& = 42 }

main := () -> () {
    provider :: Refusing = (.unused = false)
    assume executor ::= Virtual#(Executor)($&provider)
    value :: Int32 = 1
    pending ::= async#(write)(.args = (.value = $&value))
    match pending { ..ok ~task { abort } ..error _ {} }
    if value != 1 { abort }
    value = 2
}
