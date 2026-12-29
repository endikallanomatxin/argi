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

run := (.selected: Virtual#(Executor)) -> () {
    assume executor ::= selected
    value :: Int32 = 1
    pending ::= async#(write)(.args = (.value = $&value))
    match pending {
        ..error _ { value = 2 }
        ..ok ~task {
            _ = unwrap_or_abort(await($&task))
            if value != 42 { abort }
        }
    }
}

main := () -> () {
    none ::= Refusing(false)
    ffi ::= ForeignFunctionInterface()
    inline_provider ::= InlineExecutor(.ffi = $&ffi)
    a ::= Virtual#(Executor)($&none)
    run(a)
    b ::= Virtual#(Executor)($&inline_provider)
    run(b)
}
