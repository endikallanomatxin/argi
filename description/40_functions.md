# Functions

A function declares named input and output fields. Every field in its
signature has an explicit type. The input fields form one logical input
structure; the output fields form one logical output structure.

```rg
add := (.left: Int32, .right: Int32) -> (.sum: Int32)  {
    sum = left + right
}
```

The body reads inputs by name and assigns output bindings by name. An output
without a default must receive a value before the function completes. A
default initializes its output once at function entry, before the body. Output
initializers execute in declaration order, and their calls, lifetime effects and
cleanup follow the same rules as body statements. The body may then replace the
initial value:

```rg
main := () -> (.status_code: Int32 = 0) {
}
```

Output defaults can refer to function inputs and earlier outputs. Their
temporaries belong to the function scope, just as temporaries in its body.

Empty `()` denotes no input or no output. A `return` leaves the function; it
does not carry a separate result expression. Results come from the output
bindings.

`main`, tests and `#run` are invoked through checked entry scopes using ordinary
function calls. Each can request `.system: System` or declare no inputs.
`main` and tests may also declare ordinary defaulted inputs.
Their output policies differ: `main` returns no values or `status_code: Int32`,
tests return `!()`, and `#run` returns values that can freeze into compiler
constants. Runtime adapters interpret process/test status; compile-time
execution enforces the constant-value boundary instead.

## Calls and results

Arguments may be named or supplied positionally in declaration order. A
positional argument cannot follow a named one:

```rg
sum ::= add(20, .right = 22)
```

A call with one output field yields that field's value. The field name can
also be written explicitly, as in `add(20, 22).sum`. A call with several
output fields yields a structure with those fields. A call with no outputs
yields `Void`.

> [!IDEA]
> A destructuring declaration could bind several output fields at once:
>
> ```rg
> quotient, remainder := divmod(7, 3)
> quotient, _ := divmod(7, 3)
> ```
>
> The binding syntax, ignored fields, and interaction with output names
> still need design. Individual fields can already be selected by name.

Inputs passed by value, by read-only reference, or by mutable reference
follow the same rules as other value uses. A named value moves into a
by-value input only with `~`; borrowing is written with `&` or `$&` at the
call site. `$&` permits mutation but does not imply exclusive access.

The local input binding is constant. A stored mutable reference still
permits writes to its referent. To take a mutable reference to the input
slot itself, first copy or move the value into a mutable local.

## Pipe expressions

The pipe operator offers a call style similar to `object.method()` while
calling an ordinary function.

The pipe operator passes its left-hand value into a call on the right. `_`
marks where that value is used. When the left-hand call has several output
fields, `_` denotes the whole result structure; `_.field` selects one field:

```rg
result ::= 20 | add(.left = _, .right = 22)
sum ::= point | add(.left = _.x, .right = _.y)
is_error ::= value | is(_, ..error)
wide ::= small | convert#(.to: Int64)(_)
```

The placeholder may be borrowed explicitly, for example
`value | inspect(.item = &_)` or `value | change(.item = $&_)`.
It may also occupy a positional argument, including one in a built-in call.
Pipes may be chained. The right-hand call must contain a placeholder; the
left-hand value is not silently inserted into an arbitrary argument.

Call-site comptime type arguments can be positional, in declaration order:

```rg
value ::= identity#(Int32)(.value = 42)
```

Named comptime arguments remain available when a parameter needs to be
identified explicitly. Positional type arguments use `#(Type, OtherType)`;
named arguments use `#(.t: Type, .other: OtherType)`.

## Function variants

An ordinary function has one identity in its module namespace. It cannot be
overloaded by changing runtime inputs or compile-time parameters. Generic
functions specialize that single declaration.

Multiple dispatch selects implementations of [contract operations](135_contracts.md).
Calls with multiple applicable operation identities require qualification;
incomparable most-specific implementations are rejected as ambiguous.

A function definition value can be marked `once`, as in
`acquire := once Args -> Result { ... }`. Aliases retain its identity and
single-use restriction. See [Once functions](42_once.md) for entrypoint and
reachability rules.

A defined C-ABI function can annotate its definition value:
`compare := (...) -> (...): CFunction { ... }`. The same value can be marked
once, but once functions cannot be selected as C callbacks. C-ABI definitions
remain concrete; parameterized C-ABI definitions are rejected.

> [!IDEA]
> Anonymous functions could use the same input, output, and body syntax as
> named functions when passed as values:
>
> ```rg
> apply(.operation = (.value: Int32) -> (.result: Int32) := {
>     result = value + 1
> })
> ```
>
> Captures, lifetime rules, and how such functions are typed remain open.

> [!IDEA]
> An explicit memoization wrapper could cache a function's result for equal
> inputs. It would need rules for side effects, input equality, and the
> ownership and validity of cached results.

### Pipe evaluation and placeholder scope

A pipe evaluates its left operand before the right expression's arguments.
Calls and other computed left operands run once even when `_` appears multiple
times. Lvalues retain their storage identity: borrowing `$&_` can modify the
original object, and effectful indices or projection bases are evaluated once.
Ordinary argument evaluation order, copy/move rules, and borrow lifetimes apply.
A produced owned value transfers into a consuming argument without an implicit
copy. Passing that same result to two consuming arguments is a move error;
copyable values may be used repeatedly. Short-circuited expressions do not evaluate their skipped pipe stages.

Placeholders may appear inside arithmetic, comparisons, indexing, dereferences,
choices, and nested call arguments. A grouped right expression uses ordinary
square-bracket grouping, for example `number | [_ * 2 + 1]`. Qualified calls and
explicit or inferred comptime arguments use the same syntax as ordinary calls:

```rg
result ::= value | module.identity#(.t: Int32)(.value = _ + 1)
```

Each nested pipe binds placeholders in its own right operand. Its left operand
can use the enclosing pipe's placeholder. An independent nested pipe does not
satisfy the enclosing stage's placeholder requirement:

```rg
sum ::= 5 | add(.left = _ | identity(.value = _), .right = _)
-- This lacks an outer placeholder and is rejected:
-- 5 | identity(.value = 2 | identity(.value = _))
```

Pipes bind more tightly than multiplication and addition, retaining the same
precedence as direct call/postfix expressions. Use `[a + b] | process(_)` to
pipe the sum, or `[value | transform(_)] * scale` to group the transformed value.
Trailing error operators apply to the completed pipe stage. For example,
`value | transform(_)!!!` means `[value | transform(_)]!!!`, and
`value | first(_)! | second(_)!` propagates after each stage. This applies to
`!`, `!! context`, and `!!!`, including its optional reporting block. Error
operators inside call arguments or explicit brackets keep their ordinary scope:
`value | combine(_, other()!)!` propagates the nested argument independently.

The right operand is a call or another primary expression, so a complete
arithmetic right operand uses brackets. Braces remain lexical blocks.
