#!/usr/bin/env bash
# 04-run-tests.sh — Main test orchestrator for VCF storage performance tests
# Runs fio benchmarks across storage targets with parallel execution and checkpoint/resume
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/00-config.sh"
source "${LIB_DIR}/vm-helpers.sh"
source "${LIB_DIR}/wait-helpers.sh"

# ============================================================================
# CLI Flags
# ============================================================================
MODE=""              # quick, overview, rank, scale-test, or empty (full)
RUN_RANK=false
SCALE_TEST_MODE=false      # --scale-test: ramp VM count to find density ceiling
SCALE_RATE_IOPS_CLI=""     # --rate-iops: override SCALE_RATE_IOPS
SCALE_LATENCY_SLA_CLI=""   # --latency-sla: override SCALE_LATENCY_SLA_MS
PARALLEL_COUNT="${DEFAULT_PARALLEL}"
POOL_FILTER=""       # --pool: only run on matching storage targets
PROFILE_FILTER=""    # --filter: only run matching fio profiles
EXCLUDE_PATTERN=""   # --exclude: skip matching tests
RESUME=false         # --resume: resume from checkpoint
DRY_RUN=false        # --dry-run: preview test matrix only

usage() {
    cat <<'EOF'
Usage: 04-run-tests.sh [OPTIONS]

Options:
  --quick           Quick mode: minimal test matrix (1 disk, 1 profile, 1 BS, 30s)
  --overview        Overview mode: reduced matrix (3 profiles, 2 BS, 60s)
  --rank            Rank mode: 3 targeted workloads per target, weighted composite scoring
  --scale-test      Capacity test: ramp VM count until write-p99 SLA breaches (requires --pool)
  --rate-iops N     Per-VM IOPS cap for --scale-test (default: ${SCALE_RATE_IOPS:-500})
  --latency-sla MS  Aggregate write-p99 SLA in ms for --scale-test (default: ${SCALE_LATENCY_SLA_MS:-5})
  --parallel N      Number of parallel VMs (default: 3, max: 6)
  --pool PATTERN    Only test storage targets matching PATTERN
  --filter PATTERN  Only run fio profiles matching PATTERN
  --exclude PATTERN Skip tests matching PATTERN
  --run ID          Use a specific run ID (results/runs/<ID>)
  --resume          Resume from last checkpoint
  --dry-run         Preview test matrix without running
  -h, --help        Show this help
EOF
}

# Parse arguments
while [[ $# -gt 0 ]]; do
    case "$1" in
        --quick)        MODE="quick"; shift ;;
        --overview)     MODE="overview"; shift ;;
        --rank)         MODE="rank"; RUN_RANK=true; shift ;;
        --scale-test)   SCALE_TEST_MODE=true; MODE="scale-test"; shift ;;
        --rate-iops)    SCALE_RATE_IOPS_CLI="$2"; shift 2 ;;
        --latency-sla)  SCALE_LATENCY_SLA_CLI="$2"; shift 2 ;;
        --parallel)     PARALLEL_COUNT="$2"; shift 2 ;;
        --pool)         POOL_FILTER="$2"; shift 2 ;;
        --filter)       PROFILE_FILTER="$2"; shift 2 ;;
        --exclude)      EXCLUDE_PATTERN="$2"; shift 2 ;;
        --run)
            export RUN_ID="$2"; shift 2
            RESULTS_DIR="${RESULTS_BASE_DIR}/runs/${RUN_ID}"
            CHECKPOINT_FILE="${RESULTS_DIR}/.checkpoint"
            STORAGE_TARGETS_FILE="${RESULTS_DIR}/storage-targets.txt"
            ;;
        --resume)   RESUME=true; shift ;;
        --dry-run)  DRY_RUN=true; shift ;;
        -h|--help)  usage; exit 0 ;;
        *)          log_error "Unknown option: $1"; usage; exit 1 ;;
    esac
done

# Mutual exclusion: --quick/--overview/--rank/--scale-test are alternatives
_mode_count=0
[[ "${MODE}" == "quick" ]] && _mode_count=$(( _mode_count + 1 ))
[[ "${MODE}" == "overview" ]] && _mode_count=$(( _mode_count + 1 ))
[[ "${MODE}" == "rank" ]] && _mode_count=$(( _mode_count + 1 ))
${SCALE_TEST_MODE} && [[ "${MODE}" != "scale-test" ]] && _mode_count=$(( _mode_count + 1 ))
if (( _mode_count > 1 )); then
    log_error "--quick, --overview, --rank, and --scale-test are mutually exclusive"
    exit 1
fi
unset _mode_count

# --scale-test requires --pool (resolves to exactly one storage target)
if ${SCALE_TEST_MODE}; then
    if [[ -z "${POOL_FILTER}" ]]; then
        log_error "--scale-test requires --pool <storage-target>"
        exit 1
    fi
    [[ -n "${SCALE_RATE_IOPS_CLI}" ]] && SCALE_RATE_IOPS="${SCALE_RATE_IOPS_CLI}"
    [[ -n "${SCALE_LATENCY_SLA_CLI}" ]] && SCALE_LATENCY_SLA_MS="${SCALE_LATENCY_SLA_CLI}"
fi

# Clamp parallel count
if (( PARALLEL_COUNT > MAX_PARALLEL )); then
    log_warn "Clamping parallel count from ${PARALLEL_COUNT} to ${MAX_PARALLEL}"
    PARALLEL_COUNT="${MAX_PARALLEL}"
fi

# ============================================================================
# Mode Overrides
# ============================================================================
apply_mode_overrides() {
    case "${MODE}" in
        quick)
            DISK_SIZES=("${QUICK_DISK_SIZES[@]}")
            FIO_PROFILES=("${QUICK_FIO_PROFILES[@]}")
            FIO_BLOCK_SIZES=("${QUICK_FIO_BLOCK_SIZES[@]}")
            CONCURRENCY_LEVELS=("${QUICK_CONCURRENCY_LEVELS[@]}")
            FIO_RUNTIME="${QUICK_FIO_RUNTIME}"
            log_info "Quick mode: 1 disk, 1 profile, 1 BS, ${FIO_RUNTIME} runtime"
            ;;
        overview)
            DISK_SIZES=("${OVERVIEW_DISK_SIZES[@]}")
            FIO_PROFILES=("${OVERVIEW_FIO_PROFILES[@]}")
            FIO_BLOCK_SIZES=("${OVERVIEW_FIO_BLOCK_SIZES[@]}")
            CONCURRENCY_LEVELS=("${OVERVIEW_CONCURRENCY_LEVELS[@]}")
            FIO_RUNTIME="${OVERVIEW_FIO_RUNTIME}"
            log_info "Overview mode: 1 disk, 3 profiles, 2 BS, ${FIO_RUNTIME} runtime"
            ;;
        rank)
            DISK_SIZES=("${RANK_DISK_SIZES[@]}")
            FIO_PROFILES=("${RANK_FIO_PROFILES[@]}")
            FIO_BLOCK_SIZES=("${RANK_FIO_BLOCK_SIZES[@]}")
            CONCURRENCY_LEVELS=("${RANK_CONCURRENCY_LEVELS[@]}")
            FIO_RUNTIME="${RANK_FIO_RUNTIME}"
            log_info "Rank mode: 3 targeted workloads per target, ${FIO_RUNTIME} runtime"
            ;;
    esac
}

# ============================================================================
# Pattern Matching
# ============================================================================

# Check if a string matches a glob pattern
matches_pattern() {
    local string="$1"
    local pattern="$2"
    [[ -z "${pattern}" ]] && return 0
    # shellcheck disable=SC2254
    case "${string}" in
        *${pattern}*) return 0 ;;
        *) return 1 ;;
    esac
}

# Check if a test combination should run
should_run_test() {
    local target="$1"
    local profile="$2"
    local block_size="$3"
    local disk_size="$4"
    local concurrency="$5"

    local test_id="${target}/${profile}/${block_size}/${disk_size}G/j${concurrency}"

    # Pool filter
    if [[ -n "${POOL_FILTER}" ]] && ! matches_pattern "${target}" "${POOL_FILTER}"; then
        return 1
    fi

    # Profile filter
    if [[ -n "${PROFILE_FILTER}" ]] && ! matches_pattern "${profile}" "${PROFILE_FILTER}"; then
        return 1
    fi

    # Exclude pattern
    if [[ -n "${EXCLUDE_PATTERN}" ]] && matches_pattern "${test_id}" "${EXCLUDE_PATTERN}"; then
        return 1
    fi

    return 0
}

# Check if a profile has a fixed block size (ignores FIO_BLOCK_SIZES iteration)
is_fixed_bs_profile() {
    local profile="$1"
    case "${profile}" in
        db-oltp.fio|app-server.fio|data-pipeline.fio) return 0 ;;
        *) return 1 ;;
    esac
}

# ============================================================================
# Checkpoint / Resume
# ============================================================================

# Record a completed test in the checkpoint file
checkpoint_save() {
    local test_id="$1"
    mkdir -p "$(dirname "${CHECKPOINT_FILE}")"
    echo "${test_id}" >> "${CHECKPOINT_FILE}"
}

# Check if a test has already been completed (for resume)
checkpoint_exists() {
    local test_id="$1"
    [[ -f "${CHECKPOINT_FILE}" ]] && grep -qF "${test_id}" "${CHECKPOINT_FILE}"
}

# ============================================================================
# Test Matrix Generation
# ============================================================================

# Build the full test matrix as an array of test specs
# Format: "target:profile:block_size:disk_size:concurrency:vm_name"
build_test_matrix() {
    local -n _matrix="$1"
    local targets
    targets="$(get_all_storage_targets)" || return 1

    local total=0
    local skipped=0

    while IFS= read -r target; do
        [[ -z "${target}" ]] && continue

        for profile in "${FIO_PROFILES[@]}"; do
            local block_sizes_for_profile=("${FIO_BLOCK_SIZES[@]}")
            if is_fixed_bs_profile "${profile}"; then
                block_sizes_for_profile=("fixed")
            fi

            for block_size in "${block_sizes_for_profile[@]}"; do
                # Rank mode: only run the 3 specific profile+block_size combos
                if [[ "${MODE}" == "rank" ]]; then
                    case "${profile}:${block_size}" in
                        random-rw.fio:4k|sequential-rw.fio:1m|mixed-70-30.fio:4k) ;;
                        *) continue ;;
                    esac
                fi

                for disk_size in "${DISK_SIZES[@]}"; do
                    for concurrency in "${CONCURRENCY_LEVELS[@]}"; do
                        total=$(( total + 1 ))

                        if ! should_run_test "${target}" "${profile}" "${block_size}" "${disk_size}" "${concurrency}"; then
                            skipped=$(( skipped + 1 ))
                            continue
                        fi

                        local vm_name
                        vm_name="$(generate_vm_name "${target}" "${profile}" "${block_size}" "${disk_size}" "${concurrency}")"
                        local test_id="${target}/${profile}/${block_size}/${disk_size}G/j${concurrency}"

                        # Skip if already completed (resume mode)
                        if ${RESUME} && checkpoint_exists "${test_id}"; then
                            log_debug "Skipping (already completed): ${test_id}"
                            skipped=$(( skipped + 1 ))
                            continue
                        fi

                        _matrix+=("${target}:${profile}:${block_size}:${disk_size}:${concurrency}:${vm_name}")
                    done
                done
            done
        done
    done <<< "${targets}"

    log_info "Test matrix: ${#_matrix[@]} tests to run (${skipped} skipped, ${total} total combinations)"
}

# ============================================================================
# Dry Run
# ============================================================================

print_test_matrix() {
    local -a matrix=()
    build_test_matrix matrix

    echo ""
    echo "============================================"
    echo "Test Matrix Preview (Dry Run)"
    echo "============================================"
    echo ""
    printf "%-30s %-18s %-8s %-6s %-5s %-40s\n" \
        "TARGET" "PROFILE" "BS" "DISK" "JOBS" "VM NAME"
    printf "%-30s %-18s %-8s %-6s %-5s %-40s\n" \
        "------" "-------" "--" "----" "----" "-------"

    for entry in "${matrix[@]}"; do
        IFS=':' read -r target profile block_size disk_size concurrency vm_name <<< "${entry}"
        printf "%-30s %-18s %-8s %-6s %-5s %-40s\n" \
            "${target}" "${profile}" "${block_size}" "${disk_size}G" "${concurrency}" "${vm_name}"
    done

    echo ""
    echo "Total tests: ${#matrix[@]}"
    echo "Parallel VMs: ${PARALLEL_COUNT}"
    echo "FIO runtime: ${FIO_RUNTIME}"
    echo ""

    # Estimate time
    local batches=$(( (${#matrix[@]} + PARALLEL_COUNT - 1) / PARALLEL_COUNT ))
    local runtime_secs
    runtime_secs="$(echo "${FIO_RUNTIME}" | sed 's/s$//')"
    local ramp_secs
    ramp_secs="$(echo "${FIO_RAMP_TIME}" | sed 's/s$//')"
    local setup_overhead=180  # ~3 min per batch for clone + boot + SSH
    local per_batch=$(( runtime_secs + ramp_secs + setup_overhead ))
    local total_secs=$(( batches * per_batch ))

    echo "Estimated batches: ${batches}"
    echo "Estimated time per batch: ~$(_format_duration ${per_batch})"
    echo "Estimated total time: ~$(_format_duration ${total_secs})"
    echo "============================================"
}

# ============================================================================
# Single Test Execution
# ============================================================================

# Run a single test (create VM, wait, collect results, cleanup)
# Usage: run_single_test <target> <profile> <block_size> <disk_size> <concurrency> <vm_name>
run_single_test() {
    local target="$1"
    local profile="$2"
    local block_size="$3"
    local disk_size="$4"
    local concurrency="$5"
    local vm_name="$6"

    local test_id="${target}/${profile}/${block_size}/${disk_size}G/j${concurrency}"
    local test_start
    test_start="$(date +%s)"

    log_info "Starting test: ${test_id}"

    # Look up storage target
    local datastore policy target_type
    datastore="$(get_datastore_for_target "${target}")"
    policy="$(get_policy_for_target "${target}")"
    target_type="$(get_type_for_target "${target}")"

    if [[ -z "${datastore}" ]]; then
        log_error "Unknown storage target: ${target}"
        return 1
    fi

    # Resolve VM size
    local vcpu mem_mb
    for vm_size_entry in "${VM_SIZES[@]}"; do
        IFS=':' read -r size_label size_vcpu size_mem <<< "${vm_size_entry}"
        if [[ "${size_label}" == "${DEFAULT_VM_SIZE}" ]]; then
            vcpu="${size_vcpu}"
            mem_mb="${size_mem}"
            break
        fi
    done
    vcpu="${vcpu:-4}"
    mem_mb="${mem_mb:-8192}"

    # Render fio profile
    local effective_bs="${block_size}"
    if [[ "${block_size}" == "fixed" ]]; then
        effective_bs="4k"  # Default; fixed-BS profiles define their own
    fi
    local fio_content
    fio_content="$(render_fio_profile "${FIO_PROFILES_DIR}/${profile}" "${effective_bs}" "${concurrency}")"

    # Create cloud-init seed ISO (NoCloud datasource)
    ensure_ssh_key
    local seed_iso_path
    seed_iso_path="$(create_cloud_init_iso "${vm_name}" "${fio_content}" "${SSH_PUB_KEY}")"

    # Create VM
    if ! create_test_vm "${vm_name}" "${datastore}" "${disk_size}" "${vcpu}" "${mem_mb}" \
            "${seed_iso_path}" "${target}" "${DEFAULT_VM_SIZE}" "${policy}"; then
        log_error "Failed to create VM for test: ${test_id}"
        delete_test_vm "${vm_name}" 2>/dev/null || true
        return 1
    fi

    # Wait for VM to be running
    local ip
    ip="$(wait_for_vm_running "${vm_name}" "${VM_BOOT_TIMEOUT}")" || {
        log_error "VM failed to boot: ${vm_name}"
        delete_test_vm "${vm_name}" 2>/dev/null || true
        return 1
    }

    # Wait for SSH
    wait_for_ssh "${ip}" "${VM_SSH_TIMEOUT}" || {
        log_error "SSH not available on VM: ${vm_name} (${ip})"
        delete_test_vm "${vm_name}" 2>/dev/null || true
        return 1
    }

    # Wait for fio to complete
    log_info "Waiting for fio to complete on ${vm_name} (${ip})..."
    local fio_start
    fio_start="$(date +%s)"
    local fio_done=false

    while true; do
        local elapsed=$(( $(date +%s) - fio_start ))
        if (( elapsed >= FIO_COMPLETION_TIMEOUT )); then
            log_error "fio timed out on ${vm_name} after ${FIO_COMPLETION_TIMEOUT}s"
            break
        fi

        local rc=0
        check_fio_complete "${ip}" "${vm_name}" || rc=$?
        case ${rc} in
            0) fio_done=true; break ;;
            2) log_error "fio failed on ${vm_name}"; break ;;
            1) sleep 10 ;;
        esac
    done

    # Collect results
    local output_dir="${RESULTS_DIR}/${target}/${profile%.fio}/${block_size}/${disk_size}G/j${concurrency}"
    if ${fio_done}; then
        collect_vm_results "${ip}" "${vm_name}" "${output_dir}" || {
            log_warn "Failed to collect results from ${vm_name}"
        }

        # Save test metadata
        cat > "${output_dir}/test-metadata.json" <<METAEOF
{
    "test_id": "${test_id}",
    "storage_target": "${target}",
    "storage_type": "${target_type}",
    "datastore": "${datastore}",
    "policy": "${policy}",
    "fio_profile": "${profile}",
    "block_size": "${block_size}",
    "disk_size_gb": ${disk_size},
    "concurrency": ${concurrency},
    "vm_name": "${vm_name}",
    "vm_ip": "${ip}",
    "vm_size": "${DEFAULT_VM_SIZE}",
    "vcpu": ${vcpu},
    "memory_mb": ${mem_mb},
    "fio_runtime": "${FIO_RUNTIME}",
    "fio_ramp_time": "${FIO_RAMP_TIME}",
    "fio_iodepth": ${FIO_IODEPTH},
    "timestamp": "$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
}
METAEOF

        # Save checkpoint
        checkpoint_save "${test_id}"
        log_info "Test completed: ${test_id} (duration: $(_format_duration $(( $(date +%s) - test_start ))))"
    else
        log_error "Test failed: ${test_id}"
    fi

    # Cleanup VM
    delete_test_vm "${vm_name}"

    ${fio_done}
}

# ============================================================================
# Batch Execution
# ============================================================================

# Run a batch of tests in parallel
# Usage: run_batch <test_specs...>
run_batch() {
    local -a specs=("$@")
    local batch_size=${#specs[@]}

    # Sync barrier — all VMs in this batch start fio at the same wall-clock
    # epoch, eliminating the first-mover penalty. Exported here so the
    # per-test subshells inherit the same value via render_cloud_init().
    export FIO_START_EPOCH=$(( $(date +%s) + SYNC_BARRIER_SECS ))
    log_info "Running batch of ${batch_size} tests (fio start epoch: ${FIO_START_EPOCH}, +${SYNC_BARRIER_SECS}s)..."

    local -A batch_pids=()
    local -A batch_results=()

    for spec in "${specs[@]}"; do
        IFS=':' read -r target profile block_size disk_size concurrency vm_name <<< "${spec}"

        (
            run_single_test "${target}" "${profile}" "${block_size}" "${disk_size}" "${concurrency}" "${vm_name}"
        ) &
        batch_pids["${vm_name}"]=$!
    done

    # Wait for all tests in the batch
    local succeeded=0
    local failed=0
    for vm_name in "${!batch_pids[@]}"; do
        local pid="${batch_pids[${vm_name}]}"
        if wait "${pid}"; then
            succeeded=$(( succeeded + 1 ))
        else
            failed=$(( failed + 1 ))
        fi
    done

    log_info "Batch complete: ${succeeded} succeeded, ${failed} failed"
    return $(( failed > 0 ? 1 : 0 ))
}

# ============================================================================
# Interrupt Handler
# ============================================================================

cleanup_on_interrupt() {
    log_warn ""
    log_warn "Interrupt received — cleaning up test VMs..."

    # Find and destroy any running perf-test VMs (includes scale-test "perf-scale-*")
    local vms
    vms="$(govc find "vm/${GOVC_FOLDER}" -type m -name "perf-*" 2>/dev/null || true)"
    if [[ -n "${vms}" ]]; then
        while IFS= read -r vm; do
            [[ -z "${vm}" ]] && continue
            local vm_name
            vm_name="$(basename "${vm}")"
            log_warn "Destroying VM: ${vm_name}"
            govc vm.power -off=true -force=true "${vm}" 2>/dev/null || true
            govc vm.destroy "${vm}" 2>/dev/null || true
        done <<< "${vms}"
    fi

    log_warn "Cleanup complete. Results collected so far are preserved."
    log_warn "Use --resume to continue from the last checkpoint."
    exit 130
}

# ============================================================================
# Scale Test Mode
# ============================================================================

# Resolve the single storage target for --scale-test. Exact name match wins
# over substring match — otherwise --pool foo is ambiguous when both "foo" and
# "foo-alt" exist (matches_pattern uses *foo*).
resolve_scale_pool() {
    local targets matches
    targets="$(get_all_storage_targets)" || return 1
    matches=()
    while IFS= read -r t; do
        [[ -z "${t}" ]] && continue
        # Exact match short-circuits substring search
        if [[ "${t}" == "${POOL_FILTER}" ]]; then
            echo "${t}"
            return 0
        fi
        if matches_pattern "${t}" "${POOL_FILTER}"; then
            matches+=("${t}")
        fi
    done <<< "${targets}"

    if (( ${#matches[@]} == 0 )); then
        log_error "[scale] No storage target matches --pool ${POOL_FILTER}"
        return 1
    fi
    if (( ${#matches[@]} > 1 )); then
        log_error "[scale] --pool ${POOL_FILTER} matches ${#matches[@]} targets; --scale-test needs exactly one:"
        printf '  %s\n' "${matches[@]}" >&2
        log_error "Use the exact target name to disambiguate."
        return 1
    fi
    echo "${matches[0]}"
}

# Run the full per-VM lifecycle for one scale-test VM (create, wait, run fio,
# collect, delete). Designed to run as a background subshell — N copies execute
# concurrently per ramp step, all gated on FIO_START_EPOCH.
run_scale_vm() {
    local vm_name="$1"
    local pool_name="$2"
    local datastore="$3"
    local policy="$4"
    local fio_content="$5"
    local output_dir="$6"
    local vcpu="$7"
    local mem_mb="$8"

    mkdir -p "${output_dir}"

    local seed_iso_path
    seed_iso_path="$(create_cloud_init_iso "${vm_name}" "${fio_content}" "${SSH_PUB_KEY}")" || return 1

    if ! create_test_vm "${vm_name}" "${datastore}" "${SCALE_DISK_SIZE}" "${vcpu}" "${mem_mb}" \
            "${seed_iso_path}" "${pool_name}" "${DEFAULT_VM_SIZE}" "${policy}"; then
        log_error "[scale] Failed to create VM: ${vm_name}"
        delete_test_vm "${vm_name}" 2>/dev/null || true
        return 1
    fi

    local ip
    ip="$(wait_for_vm_running "${vm_name}" "${VM_BOOT_TIMEOUT}")" || {
        log_error "[scale] VM failed to boot: ${vm_name}"
        delete_test_vm "${vm_name}" 2>/dev/null || true
        return 1
    }

    if ! wait_for_ssh "${ip}" "${VM_SSH_TIMEOUT}"; then
        log_error "[scale] SSH unavailable on ${vm_name} (${ip})"
        delete_test_vm "${vm_name}" 2>/dev/null || true
        return 1
    fi

    # Wait for fio (includes prefill + sync barrier + measurement)
    local fio_start fio_done=false
    fio_start="$(date +%s)"
    while true; do
        local elapsed=$(( $(date +%s) - fio_start ))
        if (( elapsed >= FIO_COMPLETION_TIMEOUT )); then
            log_error "[scale] fio timed out on ${vm_name} after ${FIO_COMPLETION_TIMEOUT}s"
            break
        fi
        local rc=0
        check_fio_complete "${ip}" "${vm_name}" || rc=$?
        case ${rc} in
            0) fio_done=true; break ;;
            2) log_error "[scale] fio failed on ${vm_name}"; break ;;
            1) sleep 10 ;;
        esac
    done

    if ${fio_done}; then
        collect_vm_results "${ip}" "${vm_name}" "${output_dir}" || \
            log_warn "[scale] Failed to collect results from ${vm_name}"
    fi

    delete_test_vm "${vm_name}" 2>/dev/null || true
    ${fio_done}
}

# Run one ramp step: spawn vm_count VMs concurrently, wait, aggregate.
# Per-VM fio JSON lands in ${step_dir}/vm-NN/fio-output.json.
run_scale_step() {
    local pool_name="$1"
    local vm_count="$2"
    local rate_iops="$3"
    local step_dir="$4"

    local datastore policy
    datastore="$(get_datastore_for_target "${pool_name}")"
    policy="$(get_policy_for_target "${pool_name}")"

    local vcpu mem_mb
    for vm_size_entry in "${VM_SIZES[@]}"; do
        IFS=':' read -r size_label size_vcpu size_mem <<< "${vm_size_entry}"
        if [[ "${size_label}" == "${DEFAULT_VM_SIZE}" ]]; then
            vcpu="${size_vcpu}"; mem_mb="${size_mem}"; break
        fi
    done
    vcpu="${vcpu:-4}"; mem_mb="${mem_mb:-8192}"

    mkdir -p "${step_dir}"

    # Override fio params for this step; restore at end so re-entry stays clean.
    local saved_runtime="${FIO_RUNTIME}" saved_ramp="${FIO_RAMP_TIME}"
    local saved_iodepth="${FIO_IODEPTH}" saved_filesize="${FIO_TEST_FILE_SIZE}"
    FIO_RUNTIME="${SCALE_FIO_RUNTIME}"
    FIO_RAMP_TIME="${SCALE_FIO_RAMP_TIME}"
    FIO_IODEPTH="${SCALE_FIO_IODEPTH}"
    FIO_TEST_FILE_SIZE="${SCALE_FIO_FILE_SIZE}"
    export FIO_RATE_IOPS="${rate_iops}"

    # Sync barrier — all VMs in this step start fio at this wall-clock epoch
    export FIO_START_EPOCH=$(( $(date +%s) + SYNC_BARRIER_SECS ))
    log_info "[scale] Sync barrier: fio starts at epoch ${FIO_START_EPOCH} (+${SYNC_BARRIER_SECS}s)"

    local fio_content
    fio_content="$(render_fio_profile "${FIO_PROFILES_DIR}/mixed-70-30-rated.fio" "${SCALE_FIO_BLOCK_SIZE}" 1)"

    ensure_ssh_key

    local -a pids=()
    local -a vm_names=()
    local launched=0
    for ((i=1; i<=vm_count; i++)); do
        local vm_name="perf-scale-${pool_name}-c${vm_count}-${i}"
        vm_name="$(echo "${vm_name}" | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9-' '-' | cut -c1-63)"
        vm_name="${vm_name%-}"
        vm_names+=("${vm_name}")
        local vm_output_dir="${step_dir}/vm-$(printf '%02d' "${i}")"

        (
            run_scale_vm "${vm_name}" "${pool_name}" "${datastore}" "${policy}" \
                "${fio_content}" "${vm_output_dir}" "${vcpu}" "${mem_mb}"
        ) &
        pids+=($!)
        launched=$(( launched + 1 ))

        # Stagger clone submissions so vCenter task queue does not overflow
        if (( launched % SCALE_VM_BATCH_SIZE == 0 )) && (( i < vm_count )); then
            log_info "[scale] Submitted ${launched}/${vm_count} VMs, pausing 5s..."
            sleep 5
        fi
    done

    local failed=0
    for pid in "${pids[@]}"; do
        wait "${pid}" || failed=$(( failed + 1 ))
    done

    # Restore fio params and unset per-step env so subsequent steps recompute
    FIO_RUNTIME="${saved_runtime}"; FIO_RAMP_TIME="${saved_ramp}"
    FIO_IODEPTH="${saved_iodepth}"; FIO_TEST_FILE_SIZE="${saved_filesize}"
    unset FIO_RATE_IOPS FIO_START_EPOCH

    if (( failed == vm_count )); then
        log_error "[scale] All ${vm_count} VMs failed at step"
        return 1
    fi
    if (( failed > 0 )); then
        log_warn "[scale] ${failed}/${vm_count} VMs failed; aggregating from remaining results"
    fi
    return 0
}

# Aggregate per-VM fio JSON into one CSV row.
# Output: vm_count,rate_iops,total_read_iops,total_write_iops,total_bw_mbs,
#         avg_p50_ms,avg_p95_ms,max_p99_ms,sla_pass
extract_scale_step_metrics() {
    local step_dir="$1"
    local vm_count="$2"
    local rate_iops="$3"
    local sla_ms="$4"

    local total_r=0 total_w=0 total_bw_kib=0
    local sum_p50=0 sum_p95=0 max_p99=0
    local files=0

    while IFS= read -r json; do
        [[ -z "${json}" ]] && continue
        local stats
        stats="$(jq -r '[
            (.jobs[0].read.iops // 0 | floor),
            (.jobs[0].write.iops // 0 | floor),
            ((.jobs[0].read.bw_bytes // 0) + (.jobs[0].write.bw_bytes // 0) | floor),
            (.jobs[0].write.clat_ns.percentile["50.000000"] // 0 | floor),
            (.jobs[0].write.clat_ns.percentile["95.000000"] // 0 | floor),
            (.jobs[0].write.clat_ns.percentile["99.000000"] // 0 | floor)
        ] | @tsv' "${json}" 2>/dev/null)" || stats=$'0\t0\t0\t0\t0\t0'
        [[ -z "${stats}" ]] && stats=$'0\t0\t0\t0\t0\t0'

        local r w bw p50 p95 p99
        IFS=$'\t' read -r r w bw p50 p95 p99 <<< "${stats}"
        total_r=$(( total_r + ${r%.*} ))
        total_w=$(( total_w + ${w%.*} ))
        total_bw_kib=$(( total_bw_kib + ${bw%.*} / 1024 ))
        sum_p50=$(( sum_p50 + ${p50%.*} ))
        sum_p95=$(( sum_p95 + ${p95%.*} ))
        if (( ${p99%.*} > max_p99 )); then
            max_p99="${p99%.*}"
        fi
        files=$(( files + 1 ))
    done < <(find "${step_dir}" -name "fio-output.json" -type f)

    if (( files == 0 )); then
        echo "${vm_count},${rate_iops},0,0,0,0,0,0,false"
        return
    fi

    local avg_p50_ms avg_p95_ms max_p99_ms total_bw_mbs sla_pass
    avg_p50_ms="$(awk -v s="${sum_p50}" -v n="${files}" 'BEGIN{printf "%.2f", s/n/1000000}')"
    avg_p95_ms="$(awk -v s="${sum_p95}" -v n="${files}" 'BEGIN{printf "%.2f", s/n/1000000}')"
    max_p99_ms="$(awk -v v="${max_p99}" 'BEGIN{printf "%.2f", v/1000000}')"
    total_bw_mbs="$(awk -v v="${total_bw_kib}" 'BEGIN{printf "%.2f", v/1024}')"

    sla_pass="true"
    if (( $(awk -v a="${max_p99_ms}" -v b="${sla_ms}" 'BEGIN{print (a > b)}') )); then
        sla_pass="false"
    fi

    echo "${vm_count},${rate_iops},${total_r},${total_w},${total_bw_mbs},${avg_p50_ms},${avg_p95_ms},${max_p99_ms},${sla_pass}"
}

# Main scale-test driver: doubling phase, then linear backfill between the
# last passing and first failing VM count.
scale_test_pool() {
    local pool_name="$1"
    local rate_iops="${SCALE_RATE_IOPS}"
    local sla_ms="${SCALE_LATENCY_SLA_MS}"
    local max_vms="${SCALE_MAX_VMS}"

    local scale_dir="${RESULTS_DIR}/scale-test/${pool_name}"
    local ramp_csv="${scale_dir}/ramp.csv"
    local ramp_summary="${scale_dir}/ramp-summary.json"
    mkdir -p "${scale_dir}"

    echo "vm_count,rate_iops,total_read_iops,total_write_iops,total_bw_mbs,avg_p50_ms,avg_p95_ms,max_p99_ms,sla_pass" > "${ramp_csv}"

    local suite_start
    suite_start="$(date +%s)"
    local last_pass=0 first_fail=0 resource_ceiling=false

    log_info ""
    log_info "=========================================="
    log_info "Scale Test Auto-Ramp: ${pool_name}"
    log_info "Rate: ${rate_iops} IOPS/VM | SLA: write-p99 < ${sla_ms} ms | Max: ${max_vms} VMs"
    log_info "=========================================="

    # ── Phase 1: doubling ──
    log_info ""
    log_info "--- Phase 1: Doubling ---"
    for vm_count in "${SCALE_VM_COUNTS[@]}"; do
        (( vm_count > max_vms )) && break

        log_info ""
        log_info "=== Ramp Step: ${vm_count} VMs ==="
        local step_dir="${scale_dir}/step-$(printf '%03d' "${vm_count}")-vms"
        local step_start
        step_start="$(date +%s)"

        if ! run_scale_step "${pool_name}" "${vm_count}" "${rate_iops}" "${step_dir}"; then
            log_warn "[scale] Resource ceiling hit at ${vm_count} VMs"
            first_fail="${vm_count}"
            resource_ceiling=true
            break
        fi

        local metrics
        metrics="$(extract_scale_step_metrics "${step_dir}" "${vm_count}" "${rate_iops}" "${sla_ms}")"
        echo "${metrics}" >> "${ramp_csv}"

        local p99 pass elapsed
        p99="$(echo "${metrics}" | awk -F',' '{print $8}')"
        pass="$(echo "${metrics}" | awk -F',' '{print $9}')"
        elapsed=$(( $(date +%s) - step_start ))
        log_info "[scale] ${vm_count} VMs: write-p99=${p99}ms (SLA=${sla_ms}ms) → ${pass} [$(_format_duration ${elapsed})]"

        if [[ "${pass}" == "false" ]]; then
            first_fail="${vm_count}"
            break
        fi
        last_pass="${vm_count}"
    done

    # ── Phase 2: backfill ──
    if (( first_fail > 0 && last_pass > 0 )); then
        local gap=$(( first_fail - last_pass ))
        local step_size=$(( gap / (SCALE_BACKFILL_STEPS + 1) ))
        (( step_size < 1 )) && step_size=1

        if (( gap > 1 )); then
            log_info ""
            log_info "--- Phase 2: Backfill (${last_pass} → ${first_fail}, step ${step_size}) ---"
            local vm_count=$(( last_pass + step_size ))
            while (( vm_count < first_fail )); do
                log_info ""
                log_info "=== Backfill Step: ${vm_count} VMs ==="
                local step_dir="${scale_dir}/step-$(printf '%03d' "${vm_count}")-vms"
                local step_start
                step_start="$(date +%s)"

                if ! run_scale_step "${pool_name}" "${vm_count}" "${rate_iops}" "${step_dir}"; then
                    log_warn "[scale] Resource ceiling hit at ${vm_count} during backfill"
                    break
                fi

                local metrics
                metrics="$(extract_scale_step_metrics "${step_dir}" "${vm_count}" "${rate_iops}" "${sla_ms}")"
                echo "${metrics}" >> "${ramp_csv}"

                local p99 pass elapsed
                p99="$(echo "${metrics}" | awk -F',' '{print $8}')"
                pass="$(echo "${metrics}" | awk -F',' '{print $9}')"
                elapsed=$(( $(date +%s) - step_start ))
                log_info "[scale] ${vm_count} VMs: write-p99=${p99}ms (SLA=${sla_ms}ms) → ${pass} [$(_format_duration ${elapsed})]"

                if [[ "${pass}" == "false" ]]; then
                    first_fail="${vm_count}"
                    resource_ceiling=false
                    break
                fi
                last_pass="${vm_count}"
                vm_count=$(( vm_count + step_size ))
            done
        fi
    fi

    # ── Summary ──
    local cap_line="" breach_line="" cap_iops=0 cap_p99=0 breach_p99=0
    if (( last_pass > 0 )); then
        cap_line="$(grep "^${last_pass}," "${ramp_csv}" | tail -1 || true)"
    fi
    if (( first_fail > 0 )); then
        breach_line="$(grep "^${first_fail}," "${ramp_csv}" | tail -1 || true)"
    fi
    if [[ -n "${cap_line}" ]]; then
        cap_iops="$(echo "${cap_line}" | awk -F',' '{print $3 + $4}')"
        cap_p99="$(echo "${cap_line}" | awk -F',' '{print $8}')"
    fi
    if [[ -n "${breach_line}" ]]; then
        breach_p99="$(echo "${breach_line}" | awk -F',' '{print $8}')"
    fi

    local step_count
    step_count=$(( $(wc -l < "${ramp_csv}") - 1 ))

    cat > "${ramp_summary}" <<JSONEOF
{
  "pool": "${pool_name}",
  "rate_iops": ${rate_iops},
  "latency_sla_ms": ${sla_ms},
  "capacity_vms": ${last_pass},
  "total_iops_at_capacity": ${cap_iops},
  "p99_at_capacity_ms": ${cap_p99},
  "breach_vms": ${first_fail},
  "p99_at_breach_ms": ${breach_p99},
  "resource_ceiling": ${resource_ceiling},
  "steps": ${step_count},
  "run_id": "${RUN_ID:-}",
  "timestamp": "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
}
JSONEOF

    local suite_elapsed=$(( $(date +%s) - suite_start ))
    log_info ""
    log_info "=========================================="
    log_info "Scale Test Complete"
    log_info "=========================================="
    log_info "Pool:     ${pool_name}"
    log_info "Capacity: ${last_pass} VMs at ${rate_iops} IOPS/VM (write-p99 < ${sla_ms}ms)"
    if (( first_fail > 0 )); then
        log_info "Breach:   ${first_fail} VMs (write-p99=${breach_p99}ms)"
    fi
    log_info "Steps:    ${step_count}"
    log_info "Time:     $(_format_duration ${suite_elapsed})"
    log_info "CSV:      ${ramp_csv}"
    log_info "Summary:  ${ramp_summary}"
}

# ============================================================================
# Main
# ============================================================================

main() {
    log_info "=== Phase 3: Run Storage Performance Tests ==="

    # Apply mode overrides
    apply_mode_overrides

    # Verify govc connectivity
    verify_govc_connection

    # Verify storage targets exist
    if [[ ! -f "${STORAGE_TARGETS_FILE}" ]]; then
        log_error "Storage targets file not found: ${STORAGE_TARGETS_FILE}"
        log_error "Run 03-discover-storage.sh first."
        return 1
    fi

    # Scale-test mode short-circuits the standard test matrix and runs the
    # doubling+backfill ramp against one pool. Reports come from
    # generate_scale_test_html_report, not the per-test CSV aggregator.
    if ${SCALE_TEST_MODE}; then
        local scale_pool
        scale_pool="$(resolve_scale_pool)" || return 1
        log_info "Resolved --pool ${POOL_FILTER} → ${scale_pool}"

        ensure_ssh_key
        mkdir -p "${RESULTS_DIR}"
        trap cleanup_on_interrupt INT TERM

        if ${DRY_RUN}; then
            log_info ""
            log_info "=== DRY RUN — Scale Test Preview ==="
            log_info "Pool:           ${scale_pool}"
            log_info "Rate IOPS:      ${SCALE_RATE_IOPS} per VM"
            log_info "Latency SLA:    write-p99 < ${SCALE_LATENCY_SLA_MS} ms"
            log_info "Doubling steps: ${SCALE_VM_COUNTS[*]} (capped at ${SCALE_MAX_VMS})"
            log_info "fio profile:    mixed-70-30-rated, ${SCALE_FIO_BLOCK_SIZE}, QD${SCALE_FIO_IODEPTH}, ${SCALE_FIO_FILE_SIZE}"
            log_info "Runtime:        ${SCALE_FIO_RUNTIME} + ${SCALE_FIO_RAMP_TIME} ramp"
            log_info "VM batch size:  ${SCALE_VM_BATCH_SIZE}"
            log_info "Sync barrier:   ${SYNC_BARRIER_SECS}s per step"
            log_info "No VMs will be created."
            return 0
        fi

        scale_test_pool "${scale_pool}"
        return 0
    fi

    local target_count
    target_count="$(wc -l < "${STORAGE_TARGETS_FILE}" | tr -d ' ')"
    log_info "Storage targets: ${target_count}"

    # Verify storage targets are accessible
    log_info "Verifying storage targets..."
    while IFS=: read -r label ds policy type; do
        if ! govc datastore.info "${ds}" &>/dev/null; then
            log_error "Datastore not accessible: ${ds} (target: ${label})"
            return 1
        fi
        log_debug "Verified datastore: ${ds}"
    done < "${STORAGE_TARGETS_FILE}"

    # Ensure SSH key exists
    ensure_ssh_key

    # Create results directory
    mkdir -p "${RESULTS_DIR}"

    # Build test matrix
    local -a test_matrix=()
    build_test_matrix test_matrix

    if [[ ${#test_matrix[@]} -eq 0 ]]; then
        log_warn "No tests to run (all filtered or already completed)"
        return 0
    fi

    # Dry run — print and exit
    if ${DRY_RUN}; then
        print_test_matrix
        return 0
    fi

    # Print summary
    echo ""
    log_info "Configuration:"
    log_info "  Mode:        ${MODE:-full}"
    log_info "  Tests:       ${#test_matrix[@]}"
    log_info "  Parallel:    ${PARALLEL_COUNT}"
    log_info "  FIO runtime: ${FIO_RUNTIME}"
    log_info "  Pool filter: ${POOL_FILTER:-<none>}"
    log_info "  Resume:      ${RESUME}"
    echo ""

    # Set interrupt handler
    trap cleanup_on_interrupt INT TERM

    # Execute tests in batches
    local total_tests=${#test_matrix[@]}
    local total_batches=$(( (total_tests + PARALLEL_COUNT - 1) / PARALLEL_COUNT ))
    local batch_num=0
    local overall_succeeded=0
    local overall_failed=0
    local overall_start
    overall_start="$(date +%s)"

    local -a current_batch=()

    for spec in "${test_matrix[@]}"; do
        current_batch+=("${spec}")

        if (( ${#current_batch[@]} >= PARALLEL_COUNT )); then
            batch_num=$(( batch_num + 1 ))
            log_info ""
            log_info "=== Batch ${batch_num}/${total_batches} (${#current_batch[@]} tests) ==="

            if run_batch "${current_batch[@]}"; then
                overall_succeeded=$(( overall_succeeded + ${#current_batch[@]} ))
            else
                # Count individual successes/failures from checkpoints
                for s in "${current_batch[@]}"; do
                    IFS=':' read -r t p b d c _ <<< "${s}"
                    local tid="${t}/${p}/${b}/${d}G/j${c}"
                    if checkpoint_exists "${tid}"; then
                        overall_succeeded=$(( overall_succeeded + 1 ))
                    else
                        overall_failed=$(( overall_failed + 1 ))
                    fi
                done
            fi

            current_batch=()
        fi
    done

    # Run remaining tests
    if (( ${#current_batch[@]} > 0 )); then
        batch_num=$(( batch_num + 1 ))
        log_info ""
        log_info "=== Batch ${batch_num}/${total_batches} (${#current_batch[@]} tests) ==="

        if run_batch "${current_batch[@]}"; then
            overall_succeeded=$(( overall_succeeded + ${#current_batch[@]} ))
        else
            for s in "${current_batch[@]}"; do
                IFS=':' read -r t p b d c _ <<< "${s}"
                local tid="${t}/${p}/${b}/${d}G/j${c}"
                if checkpoint_exists "${tid}"; then
                    overall_succeeded=$(( overall_succeeded + 1 ))
                else
                    overall_failed=$(( overall_failed + 1 ))
                fi
            done
        fi
    fi

    # Summary
    local overall_elapsed=$(( $(date +%s) - overall_start ))
    echo ""
    log_info "============================================"
    log_info "Test Run Complete"
    log_info "============================================"
    log_info "  Total tests:  ${total_tests}"
    log_info "  Succeeded:    ${overall_succeeded}"
    log_info "  Failed:       ${overall_failed}"
    log_info "  Duration:     $(_format_duration ${overall_elapsed})"
    log_info "  Results dir:  ${RESULTS_DIR}"
    log_info "============================================"

    if (( overall_failed > 0 )); then
        log_warn "Some tests failed. Use --resume to retry failed tests."
        return 1
    fi
}

main "$@"
