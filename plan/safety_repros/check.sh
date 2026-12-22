#!/usr/bin/env bash
# Compile only. A negative that compiles must never be executed.
set -eu
cd "$(dirname "$0")/../.."
compiler=zig-out/bin/argi
test -x "$compiler" || { echo "Run zig build first" >&2; exit 2; }
mkdir -p .zig-cache/plan-review
out=$(mktemp -d .zig-cache/plan-review/run.XXXXXXXX)
echo "Logs in $out"
passed=0 blocked=0 failed=0
probe() {
    local dir=$1 name=${1##*/} log status diagnostic result line
    log="$out/$name.log"
    if (ulimit -v 4194304 && timeout 45 "$compiler" build --frontend-jobs 1 --just-emit-obj "$out/$name.o" "$dir") >"$log" 2>&1; then
        status=0
    else
        status=$?
    fi
    diagnostic=$(head -1 "$log")
    if ((status == 0)); then
        if [[ ! -s "$out/$name.o" ]]; then result=NO_OBJECT
        elif (($# > 1)); then result=UNSAFE_ACCEPT
        else result=COMPILED
        fi
    elif ((status != 1)); then result="ERROR($status)"
    elif [[ $diagnostic == *': error: compositional safety does not yet support '* ]]; then result=BLOCKED
    elif (($# > 1)); then
        line=$(grep -nF -- "$2" "$dir/main.rg" | cut -d: -f1)
        if [[ $line =~ ^[0-9]+$ && $diagnostic == *"/$dir/main.rg:$line:"* && ${diagnostic#*: error: } =~ ^($3)$ ]]; then
            result=REJECTED
        else result=WRONG_DIAGNOSTIC
        fi
    else result=UNEXPECTED_FAILURE
    fi
    case $result in
        COMPILED|REJECTED) passed=$((passed+1));;
        BLOCKED) blocked=$((blocked+1));;
        *) failed=$((failed+1));;
    esac
    printf '%-20s %-38s %s\n' "$result" "$name" "${diagnostic#$PWD/}"
}
p=plan/safety_repros
t=tests/feature_tests
expired='reference requires live backing storage|reference observes an expired storage generation'
probe "$t/types/432_acquisition_receipt_loop"
probe "$t/types/433X_acquisition_receipt_stale" 'second ::= forward' "$expired"
for name in projected_init decision_outcome decision_custody allocation_outcome_forwarding array_view_live array_loop_heap array_view_failed_growth array_view_two_allocators array_owner_custody dynamic_array_straight dynamic_array_reserved dynamic_array_growth string_straight string_growth array_owned_strings_straight array_owned_strings array_owned_strings_loop_refreshed; do
    probe "$p/$name"
done
probe "$p/decision_custody_stale" '~saved&' "$expired"
probe "$p/array_view_stale" 'if saved&' "$expired"
probe "$p/dynamic_array_stale" 'if saved&' "$expired"
probe "$p/string_stale" 'byte_data(.text = saved)' "$expired"
probe "$p/array_owned_strings_stale" 'bytes_get(.view = selected' "$expired"
probe "$p/array_owned_strings_loop_saved" 'bytes_get(.view = first' "$expired"
probe "$t/concurrency/01_mutation_await"
probe "$t/concurrency/06X_exclusive_alias_read" 'if alias&' 'read access overlaps an active write loan'
probe "$t/polymorphism/173_virtual_relocates"
probe "$t/polymorphism/41_recursive_virtual_summaries"
probe "$t/c_interop/141X_isolated_callback_global_reference" 'Callback(.function' 'isolated callback cannot access nonplain global storage'
probe "$t/c_interop/143X_isolated_callback_unknown_native" 'Callback(.function' 'isolated callback cannot access foreign or unresolved functions'
echo "$passed verified, $blocked blocked, $failed unexpected"
((failed == 0)) || exit 1
((blocked == 0)) || exit 2
