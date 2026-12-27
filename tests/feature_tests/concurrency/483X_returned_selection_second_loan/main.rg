s := import("../../_support/returned_selection")

main := () -> (.status_code: Int32 = 0) {
    ffi ::= ForeignFunctionInterface()
    provider ::= ThreadedExecutor(.ffi = $&ffi)
    assume executor ::= Virtual#(Executor)($&provider)
    cell ::= s.Cell(1)
    handle ::= Virtual#(s.Relay)(&cell)
    other ::= s.Other(2, false)
    second ::= Virtual#(s.Relay)(&other)
    left :: s.Cell = s.Cell(0)
    right :: s.Cell = s.Cell(1)
    earlier_container ::= $&left
    saved ::= s.pick(earlier_container)
    selected ::= s.choose(s.pick($&left), s.pick($&right), left.number == 0)
    witness :: s.Witness = (.marker = 0)
    bound ::= restrict_reference#(.t: $&Int32)(.input = selected, .on = &witness)
    target ::= s.apply(handle, bound)
    pending ::= unwrap_or_abort(.value = async#(s.write)(.args = (.slot = target)))
    again ::= s.apply(second, saved)
    bad ::= unwrap_or_abort(async#(s.write)(.args = (.slot = again)))
    _ = unwrap_or_abort(await($&bad))
    _ = unwrap_or_abort(await($&pending))
    deinit(.self = $&witness)
    alias ::= s.apply(second, s.pick(earlier_container))
    if alias& != 42 { abort }
}
