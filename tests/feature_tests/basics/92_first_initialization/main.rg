read := (.source: &Int32) -> (.result: Int32) {
    result = source&
}

pick := (.first: Bool) -> (.result: Int32) {
    selected: Int32
    if first {
        selected = 40
    } else {
        selected = 2
    }
    result = read(&selected)
}

main := () -> (.status_code: Int32) {
    index :: Int32 = 0
    sum :: Int32 = 0
    while index < 2 {
        value: Int32
        value = index
        sum = sum + value
        index = index + 1
    }
    first := pick(true)
    second := pick(false)
    status_code = first + second + sum - 43
}
