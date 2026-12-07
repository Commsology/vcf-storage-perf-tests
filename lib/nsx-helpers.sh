#!/usr/bin/env bash
# lib/nsx-helpers.sh — NSX-T Policy API helpers for network lifecycle
# Source this after 00-config.sh and lib/vm-helpers.sh

# ============================================================================
# NSX Policy API Wrapper
# ============================================================================

# Generic NSX API call with HTTP status validation
# Usage: nsx_api <METHOD> <path> [json_body]
# Outputs response body on success, returns non-zero on failure
nsx_api() {
    local method="$1"
    local path="$2"
    local body="${3:-}"

    local url="${NSX_MANAGER_URL}/policy/api/v1${path}"
    local curl_args=(
        -s -k
        -X "${method}"
        -H "Content-Type: application/json"
        -u "${NSX_USERNAME}:${NSX_PASSWORD}"
        -w "\n%{http_code}"
    )

    if [[ -n "${body}" ]]; then
        curl_args+=(-d "${body}")
    fi

    local response
    response="$(curl "${curl_args[@]}" "${url}")" || {
        log_error "NSX API: curl failed for ${method} ${path}"
        return 1
    }

    local http_code
    http_code="$(echo "${response}" | tail -1)"
    local response_body
    response_body="$(echo "${response}" | sed '$d')"

    case "${method}" in
        GET)
            if [[ "${http_code}" != "200" ]]; then
                log_error "NSX API: GET ${path} returned ${http_code}"
                log_debug "Response: ${response_body}"
                return 1
            fi
            ;;
        PATCH)
            if [[ "${http_code}" != "200" ]]; then
                log_error "NSX API: PATCH ${path} returned ${http_code}"
                log_debug "Response: ${response_body}"
                return 1
            fi
            ;;
        DELETE)
            if [[ "${http_code}" != "200" && "${http_code}" != "404" ]]; then
                log_error "NSX API: DELETE ${path} returned ${http_code}"
                log_debug "Response: ${response_body}"
                return 1
            fi
            if [[ "${http_code}" == "404" ]]; then
                log_debug "NSX API: DELETE ${path} — already gone (404)"
            fi
            ;;
    esac

    echo "${response_body}"
}

# Non-policy API call (for /api/v1 endpoints)
# Usage: nsx_api_raw <METHOD> <full_path>
nsx_api_raw() {
    local method="$1"
    local path="$2"

    local url="${NSX_MANAGER_URL}${path}"
    local curl_args=(
        -s -k
        -X "${method}"
        -H "Content-Type: application/json"
        -u "${NSX_USERNAME}:${NSX_PASSWORD}"
        -w "\n%{http_code}"
    )

    local response
    response="$(curl "${curl_args[@]}" "${url}")" || {
        log_error "NSX API: curl failed for ${method} ${path}"
        return 1
    }

    local http_code
    http_code="$(echo "${response}" | tail -1)"
    local response_body
    response_body="$(echo "${response}" | sed '$d')"

    if [[ "${http_code}" != "200" ]]; then
        log_error "NSX API: ${method} ${path} returned ${http_code}"
        log_debug "Response: ${response_body}"
        return 1
    fi

    echo "${response_body}"
}

# ============================================================================
# Validation
# ============================================================================

# Verify NSX connectivity, T0 gateway, and transport zone
nsx_verify_connection() {
    log_info "Verifying NSX-T connection..."

    # Check required variables
    local missing=()
    [[ -z "${NSX_MANAGER_URL:-}" ]] && missing+=("NSX_MANAGER_URL")
    [[ -z "${NSX_USERNAME:-}" ]] && missing+=("NSX_USERNAME")
    [[ -z "${NSX_PASSWORD:-}" ]] && missing+=("NSX_PASSWORD")
    [[ -z "${NSX_T0_GATEWAY:-}" ]] && missing+=("NSX_T0_GATEWAY")
    [[ -z "${NSX_TRANSPORT_ZONE:-}" ]] && missing+=("NSX_TRANSPORT_ZONE")
    [[ -z "${NSX_SUBNET_CIDR:-}" ]] && missing+=("NSX_SUBNET_CIDR")
    [[ -z "${NSX_GATEWAY_IP:-}" ]] && missing+=("NSX_GATEWAY_IP")
    [[ -z "${NSX_DHCP_RANGE_START:-}" ]] && missing+=("NSX_DHCP_RANGE_START")
    [[ -z "${NSX_DHCP_RANGE_END:-}" ]] && missing+=("NSX_DHCP_RANGE_END")

    if (( ${#missing[@]} > 0 )); then
        log_error "Missing required NSX variables: ${missing[*]}"
        return 1
    fi

    # Check NSX Manager connectivity
    local version_info
    version_info="$(nsx_api_raw GET /api/v1/node/version)" || {
        log_error "Cannot connect to NSX Manager at ${NSX_MANAGER_URL}"
        return 1
    }

    local nsx_version
    nsx_version="$(echo "${version_info}" | jq -r '.product_version // "unknown"')"
    log_info "NSX Manager version: ${nsx_version}"

    # Verify T0 gateway exists
    log_info "Verifying T0 gateway: ${NSX_T0_GATEWAY}"
    nsx_api GET "/infra/tier-0s/${NSX_T0_GATEWAY}" > /dev/null || {
        log_error "T0 gateway not found: ${NSX_T0_GATEWAY}"
        return 1
    }
    log_info "T0 gateway verified: ${NSX_T0_GATEWAY}"

    # Verify transport zone exists and store its path
    log_info "Verifying transport zone: ${NSX_TRANSPORT_ZONE}"
    local tz_response
    tz_response="$(nsx_api GET "/infra/sites/default/enforcement-points/default/transport-zones")" || {
        log_error "Failed to list transport zones"
        return 1
    }

    NSX_TRANSPORT_ZONE_PATH="$(echo "${tz_response}" | jq -r \
        --arg name "${NSX_TRANSPORT_ZONE}" \
        '.results[] | select(.display_name == $name) | .path // empty' | head -1)"

    if [[ -z "${NSX_TRANSPORT_ZONE_PATH}" ]]; then
        log_error "Transport zone not found: ${NSX_TRANSPORT_ZONE}"
        log_debug "Available zones: $(echo "${tz_response}" | jq -r '.results[].display_name')"
        return 1
    fi
    log_info "Transport zone verified: ${NSX_TRANSPORT_ZONE} (${NSX_TRANSPORT_ZONE_PATH})"

    export NSX_TRANSPORT_ZONE_PATH
}

# ============================================================================
# Realization Polling
# ============================================================================

# Wait for an NSX intent path to be realized
# Usage: nsx_wait_for_realization <intent_path> [timeout]
nsx_wait_for_realization() {
    local intent_path="$1"
    local max_wait="${2:-${NSX_REALIZATION_TIMEOUT:-120}}"
    local start_time
    start_time="$(date +%s)"

    log_info "Waiting for realization: ${intent_path} (timeout: ${max_wait}s)"

    local encoded_path
    encoded_path="$(python3 -c "import urllib.parse; print(urllib.parse.quote('${intent_path}', safe=''))" 2>/dev/null || echo "${intent_path}")"

    while true; do
        local elapsed=$(( $(date +%s) - start_time ))
        if (( elapsed >= max_wait )); then
            log_error "Timeout waiting for realization of ${intent_path} after ${max_wait}s"
            return 1
        fi

        local status_response
        status_response="$(nsx_api GET "/infra/realized-state/status?intent_path=${encoded_path}" 2>/dev/null)" || {
            sleep 5
            continue
        }

        local consolidated_status
        consolidated_status="$(echo "${status_response}" | jq -r '.consolidated_status.consolidated_status // empty')"

        case "${consolidated_status}" in
            SUCCESS)
                log_info "Realization complete: ${intent_path} (elapsed: ${elapsed}s)"
                return 0
                ;;
            ERROR)
                log_error "Realization failed for ${intent_path}"
                log_debug "Status: $(echo "${status_response}" | jq -c '.')"
                return 1
                ;;
            *)
                log_debug "Realization status: ${consolidated_status:-pending} (elapsed: ${elapsed}s)"
                sleep 5
                ;;
        esac
    done
}

# ============================================================================
# State File Management
# ============================================================================

_nsx_state_file() {
    echo "${RESULTS_BASE_DIR:-.}/.nsx-state"
}

# Save a resource to the state file
# Usage: nsx_state_save <type> <id>
nsx_state_save() {
    local type="$1"
    local id="$2"
    local state_file
    state_file="$(_nsx_state_file)"
    mkdir -p "$(dirname "${state_file}")"
    echo "${type}:${id}" >> "${state_file}"
    log_debug "NSX state saved: ${type}:${id}"
}

# Check if NSX resources exist (state file is non-empty)
nsx_resources_exist() {
    local state_file
    state_file="$(_nsx_state_file)"
    [[ -f "${state_file}" ]] && [[ -s "${state_file}" ]]
}

# Load network segment from state file and export as GOVC_NETWORK
nsx_load_network() {
    local state_file
    state_file="$(_nsx_state_file)"
    if [[ ! -f "${state_file}" ]]; then
        return 1
    fi

    local seg
    seg="$(grep "^segment:" "${state_file}" | tail -1 | cut -d: -f2)"
    if [[ -n "${seg}" ]]; then
        export GOVC_NETWORK="${seg}"
        log_info "Loaded NSX segment as GOVC_NETWORK: ${seg}"
        return 0
    fi
    return 1
}

# ============================================================================
# Resource Creation (order: DHCP → T1 → Segment)
# ============================================================================

# Extract prefix length from CIDR
_nsx_prefix_len() {
    echo "${NSX_SUBNET_CIDR}" | cut -d/ -f2
}

# Create DHCP server configuration
# server_address uses a dedicated /30 (100.96.1.1/30) to avoid overlap with the segment subnet
nsx_create_dhcp_server() {
    local dhcp_id="perf-test-dhcp"

    log_info "Creating DHCP server config: ${dhcp_id}"

    local body
    body="$(jq -n \
        --arg name "${dhcp_id}" \
        --arg server_addr "100.96.1.1/30" \
        '{
            display_name: $name,
            server_address: $server_addr,
            lease_time: 86400,
            resource_type: "DhcpServerConfig"
        }')"

    nsx_api PATCH "/infra/dhcp-server-configs/${dhcp_id}" "${body}" > /dev/null || {
        log_error "Failed to create DHCP server config"
        return 1
    }

    nsx_state_save "dhcp" "${dhcp_id}"
    log_info "DHCP server config created: ${dhcp_id}"
}

# Create T1 gateway linked to T0 and DHCP
nsx_create_t1_gateway() {
    local t1_id="perf-test-t1"

    log_info "Creating T1 gateway: ${t1_id}"

    local body
    body="$(jq -n \
        --arg name "${t1_id}" \
        --arg t0_path "/infra/tier-0s/${NSX_T0_GATEWAY}" \
        --arg dhcp_path "/infra/dhcp-server-configs/perf-test-dhcp" \
        '{
            display_name: $name,
            tier0_path: $t0_path,
            dhcp_config_paths: [$dhcp_path],
            route_advertisement_types: ["TIER1_CONNECTED", "TIER1_NAT"],
            resource_type: "Tier1"
        }')"

    nsx_api PATCH "/infra/tier-1s/${t1_id}" "${body}" > /dev/null || {
        log_error "Failed to create T1 gateway"
        return 1
    }

    nsx_state_save "t1" "${t1_id}"
    nsx_wait_for_realization "/infra/tier-1s/${t1_id}"
    log_info "T1 gateway created: ${t1_id}"
}

# Create overlay segment linked to T1 with DHCP
nsx_create_segment() {
    local segment_id="perf-test-segment"
    local prefix_len
    prefix_len="$(_nsx_prefix_len)"

    log_info "Creating segment: ${segment_id}"

    local body
    body="$(jq -n \
        --arg name "${segment_id}" \
        --arg conn_path "/infra/tier-1s/perf-test-t1" \
        --arg tz_path "${NSX_TRANSPORT_ZONE_PATH}" \
        --arg gw_addr "${NSX_GATEWAY_IP}/${prefix_len}" \
        --arg dhcp_range "${NSX_DHCP_RANGE_START}-${NSX_DHCP_RANGE_END}" \
        '{
            display_name: $name,
            connectivity_path: $conn_path,
            transport_zone_path: $tz_path,
            subnets: [{
                gateway_address: $gw_addr,
                dhcp_ranges: [$dhcp_range],
                dhcp_config: {
                    resource_type: "SegmentDhcpV4Config",
                    dns_servers: ["8.8.8.8", "8.8.4.4"]
                }
            }],
            resource_type: "Segment"
        }')"

    nsx_api PATCH "/infra/segments/${segment_id}" "${body}" > /dev/null || {
        log_error "Failed to create segment"
        return 1
    }

    nsx_state_save "segment" "${segment_id}"
    nsx_wait_for_realization "/infra/segments/${segment_id}"

    export GOVC_NETWORK="${segment_id}"
    log_info "Segment created: ${segment_id} (exported as GOVC_NETWORK)"
}

# ============================================================================
# Resource Cleanup (reverse order: Segment → T1 → DHCP)
# ============================================================================

# Delete segment (remove ports first)
nsx_delete_segment() {
    local segment_id="perf-test-segment"

    log_info "Deleting segment: ${segment_id}"

    # Remove lingering segment ports
    local ports_response
    ports_response="$(nsx_api GET "/infra/segments/${segment_id}/ports" 2>/dev/null)" || true

    if [[ -n "${ports_response}" ]]; then
        local port_ids
        port_ids="$(echo "${ports_response}" | jq -r '.results[]?.id // empty' 2>/dev/null)"
        while IFS= read -r port_id; do
            [[ -z "${port_id}" ]] && continue
            log_info "  Removing segment port: ${port_id}"
            nsx_api DELETE "/infra/segments/${segment_id}/ports/${port_id}" > /dev/null 2>/dev/null || true
        done <<< "${port_ids}"
    fi

    nsx_api DELETE "/infra/segments/${segment_id}" > /dev/null || {
        log_warn "Failed to delete segment: ${segment_id}"
        return 1
    }
    log_info "Segment deleted: ${segment_id}"
}

# Delete T1 gateway (remove locale services first)
nsx_delete_t1_gateway() {
    local t1_id="perf-test-t1"

    log_info "Deleting T1 gateway: ${t1_id}"

    # Remove locale services
    local ls_response
    ls_response="$(nsx_api GET "/infra/tier-1s/${t1_id}/locale-services" 2>/dev/null)" || true

    if [[ -n "${ls_response}" ]]; then
        local ls_ids
        ls_ids="$(echo "${ls_response}" | jq -r '.results[]?.id // empty' 2>/dev/null)"
        while IFS= read -r ls_id; do
            [[ -z "${ls_id}" ]] && continue
            log_info "  Removing locale service: ${ls_id}"
            nsx_api DELETE "/infra/tier-1s/${t1_id}/locale-services/${ls_id}" > /dev/null 2>/dev/null || true
        done <<< "${ls_ids}"
    fi

    nsx_api DELETE "/infra/tier-1s/${t1_id}" > /dev/null || {
        log_warn "Failed to delete T1 gateway: ${t1_id}"
        return 1
    }
    log_info "T1 gateway deleted: ${t1_id}"
}

# Delete DHCP server configuration
nsx_delete_dhcp_server() {
    local dhcp_id="perf-test-dhcp"

    log_info "Deleting DHCP server config: ${dhcp_id}"

    nsx_api DELETE "/infra/dhcp-server-configs/${dhcp_id}" > /dev/null || {
        log_warn "Failed to delete DHCP server config: ${dhcp_id}"
        return 1
    }
    log_info "DHCP server config deleted: ${dhcp_id}"
}

# Clean up all NSX resources in reverse order
nsx_cleanup_all() {
    log_info "Cleaning up all NSX resources..."

    local rc=0

    # Delete SNAT rule if it exists
    log_info "Deleting SNAT rule: perf-test-snat"
    nsx_api DELETE "/infra/tier-0s/${NSX_T0_GATEWAY}/nat/USER/nat-rules/perf-test-snat" > /dev/null 2>/dev/null || true

    nsx_delete_segment || rc=1
    log_info "Waiting for segment deletion to propagate..."
    sleep 10

    nsx_delete_t1_gateway || rc=1
    log_info "Waiting for T1 deletion to propagate..."
    sleep 5

    nsx_delete_dhcp_server || rc=1

    # Remove state file
    local state_file
    state_file="$(_nsx_state_file)"
    rm -f "${state_file}"
    log_info "NSX state file removed"

    if (( rc == 0 )); then
        log_info "All NSX resources cleaned up successfully"
    else
        log_warn "Some NSX resources failed to clean up"
    fi

    return "${rc}"
}

# ============================================================================
# Orchestrator
# ============================================================================

# Full NSX network setup: verify → DHCP → T1 → segment
# On failure, attempts cleanup of partially created resources
nsx_setup_network() {
    log_info "Setting up NSX networking..."

    nsx_verify_connection || return 1

    local setup_failed=false

    nsx_create_dhcp_server || setup_failed=true

    if ! ${setup_failed}; then
        nsx_create_t1_gateway || setup_failed=true
    fi

    if ! ${setup_failed}; then
        nsx_create_segment || setup_failed=true
    fi

    if ${setup_failed}; then
        log_error "NSX setup failed — cleaning up partial resources"
        nsx_cleanup_all || true
        return 1
    fi

    # Create SNAT rule on T0 for outbound internet access (package installation)
    if [[ -n "${NSX_SNAT_IP:-}" ]]; then
        log_info "Creating SNAT rule: ${NSX_SUBNET_CIDR} → ${NSX_SNAT_IP}"
        local snat_body
        snat_body="$(jq -n \
            --arg src "${NSX_SUBNET_CIDR}" \
            --arg dst "${NSX_SNAT_IP}" \
            '{
                action: "SNAT",
                source_network: $src,
                translated_network: $dst,
                display_name: "perf-test-snat",
                sequence_number: 100
            }')"
        nsx_api PATCH "/infra/tier-0s/${NSX_T0_GATEWAY}/nat/USER/nat-rules/perf-test-snat" "${snat_body}" > /dev/null || {
            log_warn "Failed to create SNAT rule (VMs may lack internet access)"
        }
        nsx_state_save "snat" "perf-test-snat"
    fi

    log_info "NSX networking setup complete"
    log_info "  DHCP Server:  perf-test-dhcp"
    log_info "  T1 Gateway:   perf-test-t1"
    log_info "  Segment:      perf-test-segment"
    log_info "  GOVC_NETWORK: ${GOVC_NETWORK}"
}
