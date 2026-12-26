main := () -> () {
    token :: ExecutionWitness
    {
        cell :: Int32 = 1
        token = execution_begin(.storage = $&cell)
    }
    abort
}
