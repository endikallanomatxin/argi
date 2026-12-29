#!/usr/bin/env bash
# Negatives are always object-only, even when running positive controls.
set -eu
cd "$(dirname "$0")/../.."
run=0
if [[ $# == 1 && $1 == --run-positives ]]; then
    run=1
elif (( $# != 0 )); then
    echo "Usage: bash plan/safety_repros/check.sh [--run-positives]" >&2
    exit 1
fi
compiler=zig-out/bin/argi
test -x "$compiler" || { echo "Run zig build first" >&2; exit 2; }
mkdir -p .zig-cache/plan-review
out=$(mktemp -d .zig-cache/plan-review/run.XXXXXXXX)
echo "Logs in $out"
compiled=0 executed=0 rejected=0 blocked_positive=0 blocked_negative=0 failed=0
probe() {
    local dir=$1 name=${1##*/} log status diagnostic result line
    local source=${4:-$dir/main.rg}
    local product="$out/$name.o" emit=--just-emit-obj
    if ((run && $# == 1)); then
        product="$out/$name"
        emit=--output
    fi
    log="$out/$name.log"
    if (ulimit -v 4194304 && timeout 45 "$compiler" build --frontend-jobs 1 "$emit" "$product" "$dir") >"$log" 2>&1; then
        status=0
    else
        status=$?
    fi
    diagnostic=$(head -1 "$log")
    if ((status == 0)); then
        if [[ ! -s "$product" ]]; then result=NO_OUTPUT
        elif (($# > 1)); then result=UNSAFE_ACCEPT
        elif ((run)); then
            if (ulimit -v 4194304 && timeout 45 "$product") >>"$log" 2>&1; then
                result=EXECUTED
            else
                result="RUN_FAILED($?)"
                diagnostic=$(tail -1 "$log")
            fi
        else result=COMPILED
        fi
    elif ((status != 1)); then result="ERROR($status)"
    elif [[ $diagnostic == *': error: compositional safety does not yet support '* ]]; then result=BLOCKED
    elif (($# > 1)); then
        line=$(grep -nF -- "$2" "$source" | cut -d: -f1)
        if [[ $line =~ ^[0-9]+$ && $diagnostic == *"/$source:$line:"* && ${diagnostic#*: error: } =~ ^($3)$ ]]; then
            result=REJECTED
        else result=WRONG_DIAGNOSTIC
        fi
    else result=UNEXPECTED_FAILURE
    fi
    case $result in
        COMPILED) compiled=$((compiled+1));;
        EXECUTED) executed=$((executed+1));;
        REJECTED) rejected=$((rejected+1));;
        BLOCKED)
            if (($# > 1)); then blocked_negative=$((blocked_negative+1))
            else blocked_positive=$((blocked_positive+1))
            fi;;
        *) failed=$((failed+1));;
    esac
    printf '%-20s %-38s %s\n' "$result" "$name" "${diagnostic#$PWD/}"
}
p=plan/safety_repros
t=tests/feature_tests
expired='reference requires live backing storage|reference observes an expired storage generation'
overlap='ordinary access overlaps concurrently shared storage'
# Exercise the authority transition before any worker, FFI or allocator.
probe "$t/concurrency/344_concurrent_alias_sequential_mutation"
probe "$t/concurrency/333_concurrent_alias_copy"
probe "$t/concurrency/334X_concurrent_alias_owner_access" 'x ::= cell.value' "$overlap"
probe "$t/concurrency/346X_concurrent_alias_replacement" 'cell = Cell(2)' "$overlap"
probe "$t/concurrency/362X_concurrent_alias_branch_overlap" 'result = cell.value' "$overlap"
probe "$t/concurrency/336_concurrent_alias_disjoint_sibling"
probe "$t/concurrency/345X_concurrent_alias_container_read" 'if sum(pair)' "$overlap"
probe "$t/concurrency/456_concurrent_alias_field_recovery"
probe "$t/concurrency/457X_concurrent_alias_sibling_still_shared" 'pair.right.value = 6' "$overlap"
probe "$t/concurrency/458X_concurrent_alias_ordinary_address" 'ordinary ::= &cell' 'reference does not have authority to read this storage'
probe "$t/concurrency/459X_concurrent_alias_unused_argument" 'ignore(&pair.left)' 'reference does not have authority to read this storage'
probe "$t/concurrency/337_concurrent_alias_recovery"
access_bound="Virtual implementation cannot prove its declared access bounds"
probe "$t/concurrency/353_concurrent_alias_virtual_reader"
probe "$t/concurrency/462_concurrent_alias_erased_read"
probe "$t/concurrency/463X_concurrent_alias_erased_stale" 'value = Reader#().read(reader)' "$expired"
probe "$t/concurrency/464X_concurrent_alias_erased_access" 'b ::= Virtual' "$access_bound"
probe "$t/concurrency/357X_concurrent_alias_virtual_stale" 'if Reader#().read' "$expired"
probe "$t/concurrency/460X_concurrent_alias_undeclared_view" 'reader ::= Virtual' "$access_bound"
probe "$t/concurrency/32X_virtual_read_bound_cannot_write" 'reader ::= Virtual' "$access_bound"
probe "$t/concurrency/33X_virtual_access_bound_global" 'pure ::= Virtual' "$access_bound"
probe "$t/concurrency/452_concurrent_alias_forwarded_view"
probe "$t/concurrency/453_concurrent_alias_inline_view"
probe "$t/concurrency/454X_concurrent_alias_expired_view" 'if view&.value' "$expired"
probe "$t/concurrency/455X_concurrent_alias_view_owner" 'if cell.value' "$overlap"
probe "$t/concurrency/338X_concurrent_alias_stale_shared" 'value = view&.value' "$expired"
probe "$t/concurrency/339X_concurrent_alias_recovery_stale_ordinary" 'if old&.value' "$expired"
probe "$t/concurrency/348X_concurrent_alias_wrapper_stale" 'value = view&.value' "$expired"
probe "$t/types/432_acquisition_receipt_loop"
probe "$t/types/433X_acquisition_receipt_stale" 'second ::= forward' "$expired"
probe "$t/ownership/425_anonymous_owner_cleanup"
probe "$t/ownership/426X_anonymous_owner_expired_remainder" 'self&.number = self&.borrow&' 'reference observes an expired storage generation'
probe "$t/ownership/427_selected_owner_remainder"
probe "$t/ownership/428X_expired_stored_owner" 'self&.counter& = self&.counter&' 'reference observes an expired storage generation'
probe "$t/ownership/429_tracked_slot_transfer"
probe "$t/ownership/430X_tracked_slot_transfer_expired" 'self&.counter& = self&.counter&' 'reference observes an expired storage generation'
probe "$t/polymorphism/391_erased_owner_transfer"
probe "$t/polymorphism/392X_erased_owner_transfer_expired" 'self&.counter& = self&.counter&' 'reference observes an expired storage generation'
probe "$t/polymorphism/396_virtual_acquisition"
probe "$t/polymorphism/397X_virtual_acquisition_stale" 'n = p&' 'reference requires live backing storage'
probe "$t/polymorphism/398X_virtual_acquisition_expired_release" '..ok ~owner' 'reference observes an expired storage generation'
for name in projected_init decision_outcome decision_custody allocation_outcome_forwarding array_view_live array_loop_heap array_view_failed_growth array_view_two_allocators array_owner_custody dynamic_array_straight dynamic_array_reserved dynamic_array_growth string_straight string_growth array_owned_strings_straight array_owned_strings array_owned_strings_loop_refreshed; do
    probe "$p/$name"
done
probe "$p/decision_custody_stale" '~saved&' "$expired"
probe "$p/array_view_stale" 'if saved&' "$expired"
probe "$p/dynamic_array_stale" 'if saved&' "$expired"
probe "$p/string_stale" 'byte_data(.text = saved)' "$expired"
probe "$p/array_owned_strings_stale" 'bytes_get(.view = selected' "$expired"
probe "$p/array_owned_strings_loop_saved" 'bytes_get(.view = first' "$expired"
probe "$t/concurrency/465_execution_witness_loop"
probe "$t/concurrency/466X_execution_witness_swapped" 'trusted_execution_complete' 'execution requires a matching live witness and storage authority'
probe "$t/concurrency/467X_execution_witness_pending" 'next&= cell' 'reference does not have authority to read this storage'
probe "$t/concurrency/468X_execution_witness_repeat" '-- repeated' 'cannot move a value from an empty slot'
probe "$t/concurrency/469_execution_witness_library"
probe "$t/concurrency/470X_execution_witness_fields" 'trusted_execution_complete(.storage = next' 'execution requires a matching live witness and storage authority'
probe "$t/concurrency/471X_execution_witness_unspent" 'holder :: Holder' 'implicitly dropping an execution witness leaves its loan outstanding[.] Complete it before destroying its owner'
probe "$t/concurrency/472X_execution_storage_expiry" 'cell :: Int32' 'storage cannot expire while an execution still borrows it'
# A standalone witness cannot certify a callback or an erased submission.
pending_read='reference does not have authority to read this storage because the read access overlaps an active write loan to a pending execution'
pending_write='reference does not have authority to write this storage during a pending execution'
probe "$t/concurrency/473_execution_delivery"
probe "$t/concurrency/474X_execution_delivery_other" 'if before&' "$pending_read"
probe "$t/concurrency/475_execution_delivery_refused"
# Erasure checks an implementation once. The caller only sees the contract.
probe "$t/polymorphism/399_virtual_effect_model"
probe "$t/polymorphism/400X_virtual_model_wrong_origin" 'handle ::= Virtual' 'Virtual implementation does not refine the declared effects_like model'
probe "$t/polymorphism/401X_virtual_model_signature" 'handle ::= Virtual' "cannot use 'relay' for virtual dispatch: effects_like requires an ordinary function with the method signature, allowing only the receiver type to change"
probe "$t/polymorphism/402X_virtual_model_hidden_access" 'handle ::= Virtual' 'Virtual implementation does not refine the declared effects_like model'
probe "$t/polymorphism/403_virtual_model_capture_frame"
probe "$t/polymorphism/404X_virtual_model_missing_origin" 'handle ::= Virtual' 'Virtual implementation does not refine the declared effects_like model'
lookup="$t/_support/virtual_roles/lookup.rg"
probe "$t/polymorphism/405X_virtual_model_stale_capture" 'if self&.gate& > 0 { result = ..some self&.item' 'reference observes an expired storage generation' "$lookup"
probe "$t/polymorphism/406X_virtual_model_suspended_capture" 'if self&.gate& > 0 { result = ..some self&.item' "$pending_read" "$lookup"
probe "$t/polymorphism/407_virtual_sibling_captures"
probe "$t/polymorphism/408X_virtual_sibling_expired" '..some ref { value = ref& }' 'reference observes an expired storage generation' "$lookup"
probe "$t/polymorphism/409_virtual_capture_cleanup"
probe "$t/polymorphism/410X_virtual_capture_pending_cleanup" 'if self&.gate& > 0 { result = ..some self&.item' "$pending_read" "$lookup"
probe "$t/polymorphism/411_virtual_capture_layout"
probe "$t/polymorphism/412X_virtual_capture_layout_expired" 'if self&.gate& > 0 { result = ..some self&.item' 'reference observes an expired storage generation' "$lookup"
probe "$t/polymorphism/413X_virtual_capture_layout_origin" 'handle ::= Virtual' 'Virtual implementation cannot bind the declared observation to the same receiver role'
reservation="$t/_support/virtual_reservation/source.rg"
probe "$t/polymorphism/414_virtual_reservation_providers"
probe "$t/polymorphism/415_virtual_transient_region"
probe "$t/polymorphism/416X_virtual_region_retarget" 'result = PageSource#().reserve' 'reference observes an expired storage generation' "$reservation"
probe "$t/polymorphism/417X_virtual_expired_permit" 'permission ::= self&.gate&' 'reference observes an expired storage generation' "$reservation"
probe "$t/polymorphism/418X_virtual_expired_release" '_release_c_storage(.address = data.address' 'reference observes an expired storage generation' 'zig-out/lib/argi/core/memory/heap_allocation/Deallocator.rg'
probe "$t/polymorphism/419X_virtual_suspended_permit" 'permission ::= self&.gate&' "$pending_read" "$reservation"
probe "$t/polymorphism/420_virtual_allocator_release_strategies"
probe "$t/polymorphism/421X_virtual_allocator_local_service" 'from_pages :=' 'observation depends on storage that cannot escape this function'
probe "$t/polymorphism/422X_virtual_allocator_expired_acquisition" 'result = _memory_acquire_storage' 'reference observes an expired storage generation' 'zig-out/lib/argi/core/memory/heap_allocation/Memory.rg'
probe "$t/polymorphism/423X_virtual_allocator_expired_release" '_release_c_storage(.address = data.address' 'reference observes an expired storage generation' 'zig-out/lib/argi/core/memory/heap_allocation/Deallocator.rg'
probe "$t/polymorphism/424_virtual_allocator_switch_growth"
probe "$t/polymorphism/425X_virtual_allocator_switch_expired_view" '..ok _ { if saved& != 1' 'reference requires live backing storage'
probe "$t/polymorphism/426X_static_model_wrong_origin" 'implement Relay#(Second)' 'implementation of the selected safety contract does not refine the declared effects_like model'
probe "$t/polymorphism/427X_allocator_wrong_service" 'h ::= Virtual' 'Virtual implementation cannot bind the declared observation to the same receiver role'
probe "$t/polymorphism/428X_static_allocator_expired_acquisition" 'result = _memory_acquire_storage' 'reference observes an expired storage generation' 'zig-out/lib/argi/core/memory/heap_allocation/Memory.rg'
probe "$t/polymorphism/429_virtual_declared_captures"
probe "$t/polymorphism/430X_virtual_wrong_declared_capture" 'h ::= Virtual' 'Virtual implementation cannot bind the declared observation to the same receiver role'
probe "$t/polymorphism/431X_static_wrong_declared_capture" 'implement roles.Lookup' 'implementation of the selected safety contract cannot bind the declared observation to the same receiver role'
probe "$t/polymorphism/432X_virtual_declared_stale" 'value = ref&' 'reference observes an expired storage generation' "$lookup"
probe "$t/c_interop/405_page_release_capture"
probe "$t/c_interop/406X_page_release_stale" '_release_c_storage(.address = data.address' 'reference observes an expired storage generation' 'zig-out/lib/argi/core/memory/heap_allocation/Deallocator.rg'
probe "$t/concurrency/509_virtual_executor_contract"
probe "$t/concurrency/510X_virtual_executor_pending" 'value = 2' "$pending_write"
probe "$t/concurrency/511_virtual_executor_capture_frame"
probe "$t/concurrency/476X_execution_delivery_inline" 'value = 2' "$pending_write"
probe "$t/concurrency/477_owner_capture_loan"
probe "$t/concurrency/478X_owner_capture_alias" 'self&.counter& = self&.counter&' "$pending_read"
# Storage identity, a selected owner and its captured loan are separate.
probe "$t/ownership/466_opaque_domains_serial"
probe "$t/ownership/467X_opaque_domains_overlap" 'seal(right)' 'opaque storage must be drained and marked empty before this effect'
probe "$t/ownership/468X_opaque_domains_missing_member" 'pair ::= row.withdraw' 'opaque storage has no retained value to extract'
probe "$t/concurrency/502_opaque_domains_loan"
probe "$t/concurrency/503X_opaque_domains_conflict" 'self&.counter& = self&.counter&' "$pending_read" "$t/_support/opaque_row/row.rg"
# One actual storage version, multiple formal demands and a single residual.
probe "$t/ownership/469_opaque_domains_reopen"
probe "$t/ownership/470X_opaque_domains_shared_missing" 'items ::= row.drain_pair' 'opaque storage has no retained value to extract'
probe "$t/ownership/471X_opaque_domains_early_close" 'trusted_opaque_mark_empty(left)' 'opaque storage still contains a live value'
probe "$t/ownership/472X_opaque_domains_shared_remainder" 'trusted_opaque_mark_empty(source)' 'opaque storage still contains a live value' "$t/_support/opaque_row/domains.rg"
probe "$t/concurrency/504_opaque_domains_shared_loan"
probe "$t/concurrency/505X_opaque_domains_shared_conflict" 'self&.counter& = self&.counter&' "$pending_read" "$t/_support/opaque_row/row.rg"
# An open selection sees both the entry population and prior insertions.
probe "$t/ownership/474_opaque_population_mixed"
probe "$t/ownership/475X_opaque_population_mixed_remainder" 'trusted_opaque_mark_empty(.storage = $&owner)' 'opaque storage still contains a live value'
probe "$t/ownership/476X_opaque_population_mixed_expired" 'if selected.counter&' 'reference observes an expired storage generation'
probe "$t/concurrency/506_opaque_population_mixed_loan"
probe "$t/concurrency/507X_opaque_population_mixed_entry" 'self&.counter& = self&.counter&' "$pending_read" "$t/_support/opaque_row/row.rg"
probe "$t/concurrency/508X_opaque_population_mixed_insert" 'self&.counter& = self&.counter&' "$pending_read" "$t/_support/opaque_row/row.rg"
probe "$t/concurrency/01_mutation_await"
probe "$t/concurrency/03_shared_readers"
probe "$t/concurrency/05_failed_submit"
probe "$t/concurrency/06X_exclusive_alias_read" 'if alias&' "$pending_read"
probe "$t/concurrency/07X_exclusive_alias_write" 'alias& = 2' "$pending_write"
probe "$t/concurrency/08X_shared_write" 'value = 2' "$pending_write"
probe "$t/concurrency/10X_join_other_future" 'value = 3' "$pending_write"
probe "$t/concurrency/11X_drop_other_reader" 'value = 3' "$pending_write"
probe "$t/concurrency/21X_executor_reuses_request" 'result = Executor#(ThreadedExecutor).submit' 'cannot move a value from an empty slot'
probe "$t/concurrency/115_virtual_forwarding_executor"
probe "$t/concurrency/144_inline_execution"
probe "$t/concurrency/147_custom_inline_executor"
probe "$t/polymorphism/173_virtual_relocates"
probe "$t/polymorphism/41_recursive_virtual_summaries"
probe "$t/c_interop/141X_isolated_callback_global_reference" 'Callback(.function' 'isolated callback cannot access nonplain global storage'
probe "$t/c_interop/143X_isolated_callback_unknown_native" 'Callback(.function' 'isolated callback cannot access foreign or unresolved functions'
echo "$compiled compile-only, $executed executed, $rejected rejected at the intended use"
echo "$blocked_positive blocked positives, $blocked_negative blocked negatives, $failed unexpected"
((failed == 0)) || exit 1
((blocked_positive + blocked_negative == 0)) || exit 2
