Cell := (.view: &Int32)
Pair := (.left: Cell, .right: Cell)
put := (.destination: $&Cell, .value: &Int32) -> () {
    destination&= (.view = value)
}
make := (.a: &Int32, .b: &Int32) -> (.result: Pair) {
    put($&result.left, a)
    put($&result.right, b)
}
main := () -> () {
    x :: Int32 = 1
    y :: Int32 = 2
    pair ::= make(&x, &y)
    if pair.left.view& != 1 { abort }
    if pair.right.view& != 2 { abort }
}
