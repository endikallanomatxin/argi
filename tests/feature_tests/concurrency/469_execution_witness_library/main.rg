api := import("./api")
main := () -> () {
    cell :: Int32 = 1
    other :: Int32 = 2
    one ::= api.begin($&cell)
    two ::= api.begin($&other)
    api.finish(~two)
    api.finish(~one)
    cell = 3
    other = 4
}
