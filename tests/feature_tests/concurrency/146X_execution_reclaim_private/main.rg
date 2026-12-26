main := (.system: System) -> () {
    receipt: _ExecutionReceipt = (._handle = 1)
    _execution_complete(.receipt = $&receipt, .ffi = system.ffi)
}
