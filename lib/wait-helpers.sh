#!/usr/bin/env bash
# lib/wait-helpers.sh — Polling and parallel wait helpers for govc + SSH
# Source this after lib/vm-helpers.sh

# ============================================================================
# Retry with Backoff
# ============================================================================

# Retry a command with exponential backoff
# Usage: retry_with_backoff <max_retries> <initial_delay> <command...>
retry_with_backoff() {
    local max_retries="$1"; shift
    local delay="$1"; shift
    local attempt=1

    while (( attempt <= max_retries )); do
        if "$@"; then
            return 0
        fi
        log_warn "Attempt ${attempt}/${max_retries} failed, retrying in ${delay}s..."
        sleep "${delay}"
        delay=$(( delay * 2 ))
        if (( delay > 60 )); then
            delay=60
        fi
        attempt=$(( attempt + 1 ))
    done

    log_error "All ${max_retries} attempts failed for: $*"
    return 1
}

# ============================================================================
# Parallel VM Wait
# ============================================================================

# Wait for all VMs in a list to be running and SSH-accessible
# Populates the VM_IPS associative array (vm_name → IP)
# Usage: wait_for_all_vms_running <vm_names_array_name> <vm_ips_array_name>
# Example:
#   declare -a VM_NAMES=("vm1" "vm2")
#   declare -A VM_IPS=()
#   wait_for_all_vms_running VM_NAMES VM_IPS
wait_for_all_vms_running() {
    local -n _vm_names="$1"
    local -n _vm_ips="$2"
    local failed=0

    log_info "Waiting for ${#_vm_names[@]} VMs to be running..."

    # Start parallel wait processes
    local -A wait_pids=()
    local -A ip_files=()

    for vm_name in "${_vm_names[@]}"; do
        local ip_file
        ip_file="$(mktemp)"
        ip_files["${vm_name}"]="${ip_file}"

        (
            local ip
            ip="$(wait_for_vm_running "${vm_name}" "${VM_BOOT_TIMEOUT}")" || exit 1
            wait_for_ssh "${ip}" "${VM_SSH_TIMEOUT}" || exit 1
            echo "${ip}" > "${ip_file}"
        ) &
        wait_pids["${vm_name}"]=$!
    done

    # Collect results
    for vm_name in "${_vm_names[@]}"; do
        local pid="${wait_pids[${vm_name}]}"
        if wait "${pid}"; then
            local ip
            ip="$(cat "${ip_files[${vm_name}]}")"
            _vm_ips["${vm_name}"]="${ip}"
            log_info "VM ${vm_name} ready at ${ip}"
        else
            log_error "VM ${vm_name} failed to become ready"
            failed=$(( failed + 1 ))
        fi
        rm -f "${ip_files[${vm_name}]}"
    done

    if (( failed > 0 )); then
        log_error "${failed} VMs failed to become ready"
        return 1
    fi

    log_info "All ${#_vm_names[@]} VMs are running and SSH-accessible"
}

# ============================================================================
# fio Completion Wait
# ============================================================================

# Check if the fio perf-test service has completed on a VM
# Usage: check_fio_complete <ip> <vm_name>
# Returns 0 if complete, 1 if still running, 2 on error
check_fio_complete() {
    local ip="$1"
    local vm_name="$2"

    local active_state
    active_state="$(ssh_vm "${ip}" "systemctl show -p ActiveState --value perf-test.service" 2>/dev/null)" || return 2

    # For oneshot services with RemainAfterExit=yes, ActiveState is "active"
    # after completion (not "inactive"). Check SubState to distinguish.
    local sub_state
    sub_state="$(ssh_vm "${ip}" "systemctl show -p SubState --value perf-test.service" 2>/dev/null)" || return 2

    case "${active_state}" in
        inactive|active)
            if [[ "${sub_state}" == "exited" || "${sub_state}" == "dead" ]]; then
                local result
                result="$(ssh_vm "${ip}" "systemctl show -p Result --value perf-test.service" 2>/dev/null)" || return 2
                if [[ "${result}" == "success" ]]; then
                    log_info "fio completed successfully on ${vm_name}"
                    return 0
                else
                    log_warn "fio service failed on ${vm_name} (result: ${result})"
                    return 2
                fi
            fi
            return 1
            ;;
        activating)
            return 1
            ;;
        failed)
            log_warn "fio service failed on ${vm_name}"
            return 2
            ;;
        *)
            log_debug "fio service state on ${vm_name}: ${active_state}"
            return 1
            ;;
    esac
}

# Wait for fio to complete on all VMs
# Usage: wait_for_all_fio_complete <vm_names_array_name> <vm_ips_array_name>
wait_for_all_fio_complete() {
    local -n _fio_vm_names="$1"
    local -n _fio_vm_ips="$2"
    local start_time
    start_time="$(date +%s)"

    log_info "Waiting for fio to complete on ${#_fio_vm_names[@]} VMs (timeout: ${FIO_COMPLETION_TIMEOUT}s)..."

    # Track completion status
    local -A completed=()
    local -A errored=()

    while true; do
        local elapsed=$(( $(date +%s) - start_time ))
        if (( elapsed >= FIO_COMPLETION_TIMEOUT )); then
            log_error "Timeout waiting for fio completion after ${FIO_COMPLETION_TIMEOUT}s"
            # List VMs that haven't completed
            for vm_name in "${_fio_vm_names[@]}"; do
                if [[ -z "${completed[${vm_name}]+x}" ]] && [[ -z "${errored[${vm_name}]+x}" ]]; then
                    log_error "  Still running: ${vm_name}"
                fi
            done
            return 1
        fi

        local all_done=true
        for vm_name in "${_fio_vm_names[@]}"; do
            # Skip already completed/errored
            [[ -n "${completed[${vm_name}]+x}" ]] && continue
            [[ -n "${errored[${vm_name}]+x}" ]] && continue

            local ip="${_fio_vm_ips[${vm_name}]}"
            local rc=0
            check_fio_complete "${ip}" "${vm_name}" || rc=$?

            case ${rc} in
                0) completed["${vm_name}"]=1 ;;
                1) all_done=false ;;
                2) errored["${vm_name}"]=1 ;;
            esac
        done

        if ${all_done}; then
            break
        fi

        local done_count=$(( ${#completed[@]} + ${#errored[@]} ))
        local total=${#_fio_vm_names[@]}
        log_debug "fio progress: ${done_count}/${total} complete (elapsed: $(_format_duration ${elapsed}))"
        sleep 10
    done

    local success_count=${#completed[@]}
    local error_count=${#errored[@]}
    local total=${#_fio_vm_names[@]}

    log_info "fio completed: ${success_count}/${total} succeeded, ${error_count}/${total} failed"

    if (( error_count > 0 )); then
        log_warn "Some fio tests failed:"
        for vm_name in "${!errored[@]}"; do
            log_warn "  Failed: ${vm_name}"
        done
    fi

    # Return success if at least some completed
    (( success_count > 0 ))
}

# ============================================================================
# Generic Parallel Executor
# ============================================================================

# Execute a function in parallel with a concurrency limit
# Usage: parallel_execute <max_parallel> <func_name> <args_array_name>
# Each element of the args array is passed as the sole argument to func_name
parallel_execute() {
    local max_parallel="$1"
    local func_name="$2"
    local -n _args="$3"

    local -a pids=()
    local running=0
    local failed=0

    for arg in "${_args[@]}"; do
        # Wait if at max parallel
        while (( running >= max_parallel )); do
            for i in "${!pids[@]}"; do
                if ! kill -0 "${pids[$i]}" 2>/dev/null; then
                    wait "${pids[$i]}" || failed=$(( failed + 1 ))
                    unset 'pids[i]'
                    running=$(( running - 1 ))
                fi
            done
            if (( running >= max_parallel )); then
                sleep 1
            fi
        done

        "${func_name}" "${arg}" &
        pids+=($!)
        running=$(( running + 1 ))
    done

    # Wait for remaining
    for pid in "${pids[@]}"; do
        wait "${pid}" || failed=$(( failed + 1 ))
    done

    if (( failed > 0 )); then
        log_warn "${failed} parallel tasks failed"
        return 1
    fi
}
