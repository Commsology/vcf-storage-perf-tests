#!/usr/bin/env bash
# 01-setup-nsx.sh — Create NSX-T overlay segment with DHCP for test VMs
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/00-config.sh"
source "${LIB_DIR}/vm-helpers.sh"
source "${LIB_DIR}/nsx-helpers.sh"

# ============================================================================
# Main
# ============================================================================

main() {
    log_info "=== Phase 1: NSX Network Setup ==="

    # If state file already exists, reuse existing segment
    if nsx_resources_exist; then
        log_info "NSX resources already exist (found state file)"
        nsx_load_network || {
            log_error "Failed to load network from NSX state file"
            return 1
        }
        log_info "Reusing existing NSX segment: ${GOVC_NETWORK}"
        ensure_template_nic_attached || log_warn "Template NIC fix failed — clones may fail"
        return 0
    fi

    # Create fresh NSX resources
    nsx_setup_network || {
        log_error "NSX network setup failed"
        return 1
    }

    # Repoint the template's NIC to the newly created segment if needed.
    # Without this, vm.clone fails because the template's NIC still references
    # the previous segment's dvportgroup key.
    ensure_template_nic_attached || log_warn "Template NIC fix failed — clones may fail"

    # Print summary
    echo ""
    log_info "============================================"
    log_info "NSX Network Setup Summary"
    log_info "============================================"
    log_info "  NSX Manager:   ${NSX_MANAGER_URL}"
    log_info "  T0 Gateway:    ${NSX_T0_GATEWAY}"
    log_info "  T1 Gateway:    perf-test-t1"
    log_info "  DHCP Server:   perf-test-dhcp"
    log_info "  Segment:       perf-test-segment"
    log_info "  Subnet:        ${NSX_SUBNET_CIDR}"
    log_info "  Gateway IP:    ${NSX_GATEWAY_IP}"
    log_info "  DHCP Range:    ${NSX_DHCP_RANGE_START} - ${NSX_DHCP_RANGE_END}"
    log_info "  GOVC_NETWORK:  ${GOVC_NETWORK}"
    log_info "============================================"

    log_info "=== NSX network setup complete ==="
}

main "$@"
