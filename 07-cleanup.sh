#!/usr/bin/env bash
# 07-cleanup.sh — Destroy test VMs and optionally remove template/NSX resources
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/00-config.sh"
source "${LIB_DIR}/vm-helpers.sh"
source "${LIB_DIR}/nsx-helpers.sh"

# ============================================================================
# CLI Flags
# ============================================================================
CLEANUP_ALL=false    # --all: destroy all VMs in folder, not just perf-*
CLEANUP_TEMPLATE=false  # --template: also remove the VM template
CLEANUP_NSX=false    # --nsx: also remove NSX resources (segment, T1, DHCP)
DRY_RUN=false        # --dry-run: preview only

usage() {
    cat <<'EOF'
Usage: 07-cleanup.sh [OPTIONS]

Options:
  --all             Destroy all VMs in folder + template + NSX resources
  --template        Also remove the VM template
  --nsx             Also remove NSX resources (segment, T1 gateway, DHCP)
  --dry-run         Preview what would be destroyed
  -h, --help        Show this help
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --all)      CLEANUP_ALL=true; CLEANUP_NSX=true; shift ;;
        --template) CLEANUP_TEMPLATE=true; shift ;;
        --nsx)      CLEANUP_NSX=true; shift ;;
        --dry-run)  DRY_RUN=true; shift ;;
        -h|--help)  usage; exit 0 ;;
        *)          log_error "Unknown option: $1"; usage; exit 1 ;;
    esac
done

# ============================================================================
# Main
# ============================================================================

main() {
    log_info "=== Phase 7: Cleanup ==="

    # Verify govc connectivity
    verify_govc_connection

    # Find VMs to destroy
    local vm_pattern="perf-*"
    if ${CLEANUP_ALL}; then
        vm_pattern="*"
    fi

    local vms
    vms="$(govc find "vm/${GOVC_FOLDER}" -type m -name "${vm_pattern}" 2>/dev/null || true)"

    local vm_count=0
    if [[ -n "${vms}" ]]; then
        vm_count="$(echo "${vms}" | wc -l | tr -d ' ')"
    fi

    log_info "Found ${vm_count} VMs matching '${vm_pattern}' in folder '${GOVC_FOLDER}'"

    if (( vm_count == 0 )) && ! ${CLEANUP_TEMPLATE} && ! ${CLEANUP_NSX}; then
        log_info "Nothing to clean up."
        return 0
    fi

    # Preview
    if [[ -n "${vms}" ]]; then
        log_info "VMs to destroy:"
        while IFS= read -r vm; do
            [[ -z "${vm}" ]] && continue
            local vm_name
            vm_name="$(basename "${vm}")"
            local power_state
            power_state="$(govc vm.info -json "${vm}" 2>/dev/null | jq -r '.virtualMachines[0].runtime.powerState // "unknown"')" || power_state="unknown"
            log_info "  ${vm_name} (${power_state})"
        done <<< "${vms}"
    fi

    if ${CLEANUP_TEMPLATE}; then
        local template
        template="$(govc find -type m -name "${VM_TEMPLATE_NAME}" 2>/dev/null || true)"
        if [[ -n "${template}" ]]; then
            log_info "Template to remove: ${VM_TEMPLATE_NAME}"
        fi
    fi

    if ${CLEANUP_NSX} && nsx_resources_exist; then
        log_info "NSX resources to remove: perf-test-segment, perf-test-t1, perf-test-dhcp"
    fi

    if ${DRY_RUN}; then
        log_info "(Dry run — no changes made)"
        return 0
    fi

    # Destroy VMs
    local destroyed=0
    local failed=0

    if [[ -n "${vms}" ]]; then
        while IFS= read -r vm; do
            [[ -z "${vm}" ]] && continue
            local vm_name
            vm_name="$(basename "${vm}")"
            log_info "Destroying VM: ${vm_name}"

            # Power off first and wait for it to complete
            govc vm.power -off=true -force=true "${vm}" 2>/dev/null || true
            local wait_secs=0
            while (( wait_secs < 30 )); do
                local state
                state="$(govc vm.info -json "${vm}" 2>/dev/null | jq -r '.virtualMachines[0].runtime.powerState // "unknown"')" || state="unknown"
                [[ "${state}" == "poweredOff" || "${state}" == "unknown" ]] && break
                sleep 2
                wait_secs=$(( wait_secs + 2 ))
            done

            if govc vm.destroy "${vm}" 2>/dev/null; then
                destroyed=$(( destroyed + 1 ))
                log_info "  Destroyed: ${vm_name}"
            else
                failed=$(( failed + 1 ))
                log_warn "  Failed to destroy: ${vm_name}"
            fi
        done <<< "${vms}"
    fi

    # Remove template if requested
    if ${CLEANUP_TEMPLATE}; then
        local template
        template="$(govc find -type m -name "${VM_TEMPLATE_NAME}" 2>/dev/null || true)"
        if [[ -n "${template}" ]]; then
            log_info "Removing template: ${VM_TEMPLATE_NAME}"
            govc vm.destroy "${template}" 2>/dev/null && {
                destroyed=$(( destroyed + 1 ))
                log_info "  Template removed"
            } || {
                failed=$(( failed + 1 ))
                log_warn "  Failed to remove template"
            }
        fi
    fi

    # Remove empty VM folder
    if ${CLEANUP_ALL}; then
        log_info "Removing VM folder: ${GOVC_FOLDER}"
        govc object.destroy "vm/${GOVC_FOLDER}" 2>/dev/null || true
    fi

    # NSX cleanup
    if ${CLEANUP_NSX}; then
        if nsx_resources_exist; then
            log_info "Cleaning up NSX resources..."
            # Count tracked resources before cleanup runs (the state file is
            # deleted on success, so we can't count it after the fact).
            local nsx_count
            nsx_count="$(wc -l < "$(_nsx_state_file)" | tr -d ' ')"
            if nsx_cleanup_all; then
                destroyed=$(( destroyed + nsx_count ))
                log_info "NSX resources cleaned up"
            else
                failed=$(( failed + 1 ))
                log_warn "NSX cleanup had issues"
            fi
        else
            log_info "No NSX state file found — skipping NSX cleanup"
        fi
    fi

    # Summary
    echo ""
    log_info "============================================"
    log_info "Cleanup Summary"
    log_info "============================================"
    log_info "  Destroyed: ${destroyed}"
    log_info "  Failed:    ${failed}"
    log_info "============================================"

    (( failed == 0 ))
}

main "$@"
