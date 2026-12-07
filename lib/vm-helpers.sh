#!/usr/bin/env bash
# lib/vm-helpers.sh — VM lifecycle management via govc + direct SSH
# Source this after 00-config.sh

# ============================================================================
# Logging
# ============================================================================
_log() {
    local level="$1"; shift
    local timestamp
    timestamp="$(date '+%Y-%m-%d %H:%M:%S')"
    echo "[${timestamp}] [${level}] $*" >&2
}

log_info()  { _log "INFO"  "$@"; }
log_debug() { [[ "${DEBUG}" == "true" ]] && _log "DEBUG" "$@" || true; }
log_warn()  { _log "WARN"  "$@"; }
log_error() { _log "ERROR" "$@"; }

# ============================================================================
# Utility Functions
# ============================================================================

# Format seconds as HH:MM:SS
_format_duration() {
    local total_seconds="$1"
    local hours=$((total_seconds / 3600))
    local minutes=$(( (total_seconds % 3600) / 60 ))
    local seconds=$((total_seconds % 60))
    printf '%02d:%02d:%02d' "${hours}" "${minutes}" "${seconds}"
}

# macOS-compatible timeout shim
if ! command -v timeout &>/dev/null; then
    timeout() {
        local duration="$1"; shift
        perl -e "alarm ${duration}; exec @ARGV" -- "$@"
    }
fi

# ============================================================================
# SSH Key Management
# ============================================================================
ensure_ssh_key() {
    if [[ ! -f "${SSH_KEY_PATH}" ]]; then
        log_info "Generating SSH key pair at ${SSH_KEY_PATH}"
        ssh-keygen -t ed25519 -f "${SSH_KEY_PATH}" -N "" -q
        chmod 600 "${SSH_KEY_PATH}"
    fi
    SSH_PUB_KEY="$(cat "${SSH_KEY_PATH}.pub")"
    export SSH_PUB_KEY
}

# ============================================================================
# SSH Helpers
# ============================================================================

# Execute a command on a VM via SSH
# Usage: ssh_vm <ip> <command>
ssh_vm() {
    local ip="$1"; shift
    local cmd="$*"
    # shellcheck disable=SC2086
    timeout 30 ssh -i "${SSH_KEY_PATH}" ${SSH_OPTS} "${SSH_USER}@${ip}" "${cmd}"
}

# Execute a command on a VM via SSH with custom timeout
# Usage: ssh_vm_timeout <timeout_secs> <ip> <command>
ssh_vm_timeout() {
    local timeout_secs="$1"; shift
    local ip="$1"; shift
    local cmd="$*"
    # shellcheck disable=SC2086
    timeout "${timeout_secs}" ssh -i "${SSH_KEY_PATH}" ${SSH_OPTS} "${SSH_USER}@${ip}" "${cmd}"
}

# Copy a file to a VM via SCP
# Usage: scp_to_vm <ip> <local_path> <remote_path>
scp_to_vm() {
    local ip="$1"
    local local_path="$2"
    local remote_path="$3"
    # shellcheck disable=SC2086
    timeout 60 scp -i "${SSH_KEY_PATH}" ${SSH_OPTS} "${local_path}" "${SSH_USER}@${ip}:${remote_path}"
}

# Copy a file from a VM via SCP
# Usage: scp_from_vm <ip> <remote_path> <local_path>
scp_from_vm() {
    local ip="$1"
    local remote_path="$2"
    local local_path="$3"
    # shellcheck disable=SC2086
    timeout 60 scp -i "${SSH_KEY_PATH}" ${SSH_OPTS} "${SSH_USER}@${ip}:${remote_path}" "${local_path}"
}

# ============================================================================
# Cloud-init Rendering
# ============================================================================

# Render cloud-init template with variable substitution
# Usage: render_cloud_init <fio_content> <ssh_pub_key>
render_cloud_init() {
    local fio_content="$1"
    local ssh_pub_key="$2"
    local template="${CLOUD_INIT_TEMPLATE}"

    if [[ ! -f "${template}" ]]; then
        log_error "Cloud-init template not found: ${template}"
        return 1
    fi

    # Indent fio content for YAML block scalar (6 spaces to match template).
    # First line inherits indentation from the placeholder position; subsequent
    # lines need explicit 6-space indent.
    local indented_fio
    indented_fio="$(echo "${fio_content}" | awk 'NR==1{print} NR>1{print "      "$0}')"

    local rendered
    rendered="$(cat "${template}")"
    rendered="${rendered//\$\{SSH_PUB_KEY\}/${ssh_pub_key}}"
    rendered="${rendered//\$\{FIO_JOB_CONTENT\}/${indented_fio}}"
    rendered="${rendered//\$\{FIO_TEST_DIR\}/${FIO_TEST_DIR}}"
    rendered="${rendered//\$\{FIO_TEST_FILE_SIZE\}/${FIO_TEST_FILE_SIZE}}"
    rendered="${rendered//\$\{FIO_START_EPOCH\}/${FIO_START_EPOCH:-0}}"
    echo "${rendered}"
}

# Encode cloud-init for VMware guestinfo transport (legacy, unused with Generic images)
# Usage: render_cloud_init_guestinfo <fio_content> <ssh_pub_key>
render_cloud_init_guestinfo() {
    local fio_content="$1"
    local ssh_pub_key="$2"
    render_cloud_init "${fio_content}" "${ssh_pub_key}" | gzip -c | base64
}

# Create a NoCloud seed ISO for cloud-init delivery
# Generic cloud images use NoCloud datasource (not VMware guestinfo)
# Usage: create_cloud_init_iso <vm_name> <fio_content> <ssh_pub_key>
# Outputs: path to created ISO file
create_cloud_init_iso() {
    local vm_name="$1"
    local fio_content="$2"
    local ssh_pub_key="$3"

    local tmpdir
    tmpdir="$(mktemp -d)"
    local cidata_dir="${tmpdir}/cidata"
    mkdir -p "${cidata_dir}"

    # meta-data (required by NoCloud)
    cat > "${cidata_dir}/meta-data" <<EOF
instance-id: ${vm_name}
local-hostname: ${vm_name}
EOF

    # user-data (rendered cloud-init template)
    render_cloud_init "${fio_content}" "${ssh_pub_key}" > "${cidata_dir}/user-data"

    # Create ISO
    local iso_path="${tmpdir}/${vm_name}-seed.iso"
    hdiutil makehybrid -iso -joliet -default-volume-name cidata \
        -o "${iso_path}" "${cidata_dir}" >/dev/null 2>&1 || {
        log_error "Failed to create seed ISO for ${vm_name}"
        rm -rf "${tmpdir}"
        return 1
    }

    echo "${iso_path}"
}

# ============================================================================
# fio Profile Rendering
# ============================================================================

# Render an fio profile with parameter substitution
# Usage: render_fio_profile <profile_path> <block_size> <num_jobs>
render_fio_profile() {
    local profile_path="$1"
    local block_size="$2"
    local num_jobs="$3"

    if [[ ! -f "${profile_path}" ]]; then
        log_error "FIO profile not found: ${profile_path}"
        return 1
    fi

    # RATE_IOPS_LINE expands to "rate_iops=N" when FIO_RATE_IOPS > 0
    # (set by --scale-test), and to an empty line otherwise so the
    # profile parses cleanly when rate-capping is disabled.
    local rate_iops_line=""
    if [[ -n "${FIO_RATE_IOPS:-}" && "${FIO_RATE_IOPS}" -gt 0 ]]; then
        rate_iops_line="rate_iops=${FIO_RATE_IOPS}"
    fi

    local content
    content="$(cat "${profile_path}")"
    content="${content//\$\{RUNTIME\}/${FIO_RUNTIME}}"
    content="${content//\$\{RAMP_TIME\}/${FIO_RAMP_TIME}}"
    content="${content//\$\{BLOCK_SIZE\}/${block_size}}"
    content="${content//\$\{IODEPTH\}/${FIO_IODEPTH}}"
    content="${content//\$\{NUMJOBS\}/${num_jobs}}"
    content="${content//\$\{FILE_SIZE\}/${FIO_TEST_FILE_SIZE}}"
    content="${content//\$\{TEST_DIR\}/${FIO_TEST_DIR}}"
    content="${content//\$\{RATE_IOPS_LINE\}/${rate_iops_line}}"
    echo "${content}"
}

# ============================================================================
# Template NIC maintenance
# ============================================================================

# Ensure the VM template's NIC is bound to the current ${GOVC_NETWORK}.
# After 07-cleanup.sh --nsx + 01-setup-nsx.sh, the segment is recreated with
# a fresh dvportgroup key; the template's NIC still references the dead one
# and govc vm.clone fails with "Invalid configuration for device". Cheap to
# check on every NSX-setup run; only mutates the template when the keys differ.
ensure_template_nic_attached() {
    local template="${VM_TEMPLATE_NAME}"
    local segment="${GOVC_NETWORK:-}"

    [[ -z "${segment}" ]] && return 0
    if ! govc vm.info "${template}" &>/dev/null; then
        log_debug "Template ${template} not present — skipping NIC bind check"
        return 0
    fi

    local cur_pg new_pg
    cur_pg="$(govc vm.info -json "${template}" 2>/dev/null \
        | jq -r '.virtualMachines[0].config.hardware.device[]
                 | select(.macAddress?) | .backing.port.portgroupKey // empty' \
        | head -1)"
    new_pg="$(govc object.collect "network/${segment}" key 2>/dev/null \
        | awk 'NF{print $NF}' | head -1)"

    if [[ -z "${new_pg}" ]]; then
        log_warn "Could not resolve portgroup key for ${segment} — leaving template NIC alone"
        return 0
    fi
    if [[ "${cur_pg}" == "${new_pg}" ]]; then
        log_debug "Template NIC already bound to ${segment} (${new_pg})"
        return 0
    fi

    log_info "Template NIC bound to stale portgroup (${cur_pg:-none}); repointing to ${segment} (${new_pg})"

    local is_template
    is_template="$(govc vm.info -json "${template}" | jq -r '.virtualMachines[0].config.template')"

    if [[ "${is_template}" == "true" ]]; then
        govc vm.markasvm "${template}" || {
            log_error "Could not convert template ${template} to VM for NIC update"
            return 1
        }
    fi

    if ! govc vm.network.change -vm "${template}" -net "${segment}" ethernet-0; then
        log_error "Failed to repoint template NIC to ${segment}"
        [[ "${is_template}" == "true" ]] && govc vm.markastemplate "${template}" || true
        return 1
    fi

    if [[ "${is_template}" == "true" ]]; then
        govc vm.markastemplate "${template}" || {
            log_error "Could not restore template flag on ${template} after NIC update"
            return 1
        }
    fi

    log_info "Template NIC repointed to ${segment}"
}

# ============================================================================
# VM Lifecycle
# ============================================================================

# Create a test VM by cloning from template
# Usage: create_test_vm <name> <datastore> <disk_size_gb> <vcpu> <mem_mb> <seed_iso_path> <storage_target> <vm_size_label> [policy_name]
create_test_vm() {
    local name="$1"
    local datastore="$2"
    local disk_size_gb="$3"
    local vcpu="$4"
    local mem_mb="$5"
    local seed_iso_path="$6"
    local storage_target="$7"
    local vm_size_label="$8"
    local policy_name="${9:-}"

    log_info "Creating VM: ${name} (${vcpu} vCPU, ${mem_mb} MB, ${disk_size_gb}G disk on ${datastore})"

    # Clone from template (powered off)
    local clone_args=(
        -vm "${VM_TEMPLATE_NAME}"
        -on=false
        -ds "${datastore}"
        -folder "${GOVC_FOLDER}"
    )

    if [[ -n "${GOVC_RESOURCE_POOL}" ]]; then
        clone_args+=(-pool "${GOVC_RESOURCE_POOL}")
    fi

    # Note: govc vm.clone does not support -profile; storage policy is
    # applied to the data disk via govc vm.disk.create below.

    clone_args+=("${name}")

    log_debug "govc vm.clone ${clone_args[*]}"
    if ! timeout "${VM_CLONE_TIMEOUT}" govc vm.clone "${clone_args[@]}"; then
        log_error "Failed to clone VM: ${name}"
        return 1
    fi

    # Reconfigure CPU/memory
    log_debug "Configuring VM resources: ${vcpu} vCPU, ${mem_mb} MB"
    govc vm.change -vm "${GOVC_FOLDER}/${name}" \
        -c "${vcpu}" \
        -m "${mem_mb}"

    # Ensure network is connected
    if [[ -n "${GOVC_NETWORK}" ]]; then
        govc vm.network.change -vm "${GOVC_FOLDER}/${name}" \
            -net "${GOVC_NETWORK}" ethernet-0 2>/dev/null || true
    fi

    # Add test data disk
    log_debug "Adding ${disk_size_gb}G data disk"
    local disk_args=(
        -vm "${GOVC_FOLDER}/${name}"
        -ds "${datastore}"
        -name "${name}/testdata"
        -size "${disk_size_gb}G"
        -thick=false
    )
    if [[ -n "${policy_name}" ]]; then
        disk_args+=(-profile "${policy_name}")
    fi
    govc vm.disk.create "${disk_args[@]}"

    # Upload seed ISO and attach as CDROM for cloud-init (NoCloud datasource)
    log_debug "Uploading seed ISO to datastore"
    local ds_iso_path="${name}/${name}-seed.iso"
    govc datastore.mkdir -ds "${datastore}" "${name}" 2>/dev/null || true
    if ! govc datastore.upload -ds "${datastore}" "${seed_iso_path}" "${ds_iso_path}" 2>/dev/null; then
        log_error "Failed to upload seed ISO for ${name}"
        rm -f "${seed_iso_path}"
        return 1
    fi
    rm -rf "$(dirname "${seed_iso_path}")"

    log_debug "Attaching seed ISO as CDROM"
    local cdrom_dev
    cdrom_dev="$(govc device.cdrom.add -vm "${GOVC_FOLDER}/${name}")" || {
        log_error "Failed to add CDROM device for ${name}"
        return 1
    }
    govc device.cdrom.insert -vm "${GOVC_FOLDER}/${name}" \
        -ds "${datastore}" -device "${cdrom_dev}" "${ds_iso_path}"

    # Add labels as extra config for identification
    govc vm.change -vm "${GOVC_FOLDER}/${name}" \
        -e "perf-test.storage-target=${storage_target}" \
        -e "perf-test.vm-size=${vm_size_label}" \
        -e "perf-test.disk-size=${disk_size_gb}G"

    # Power on
    log_info "Powering on VM: ${name}"
    govc vm.power -on=true "${GOVC_FOLDER}/${name}"

    log_info "VM created and powered on: ${name}"
}

# Get the MAC address of a VM's first NIC
# Usage: get_vm_mac <name>
get_vm_mac() {
    local name="$1"
    local vm_path="${GOVC_FOLDER}/${name}"
    govc device.info -vm "${vm_path}" -json ethernet-0 2>/dev/null | jq -r '.devices[0].macAddress // empty'
}

# Look up a VM's IP from NSX DHCP leases by MAC address
# Usage: get_ip_from_dhcp <mac>
get_ip_from_dhcp() {
    local mac="$1"

    # Find the DHCP server for our T1 gateway
    local dhcp_server_id
    dhcp_server_id="$(curl -sk -X GET \
        -u "${NSX_USERNAME}:${NSX_PASSWORD}" \
        -H "Content-Type: application/json" \
        "${NSX_MANAGER_URL}/api/v1/dhcp/servers" 2>/dev/null \
        | jq -r '.results[] | select(.display_name == "perf-test-t1-dhcp-server") | .id // empty')"

    if [[ -z "${dhcp_server_id}" ]]; then
        return 1
    fi

    # Get the first pool ID
    local pool_id
    pool_id="$(curl -sk -X GET \
        -u "${NSX_USERNAME}:${NSX_PASSWORD}" \
        -H "Content-Type: application/json" \
        "${NSX_MANAGER_URL}/api/v1/dhcp/servers/${dhcp_server_id}/ip-pools" 2>/dev/null \
        | jq -r '.results[0].id // empty')"

    if [[ -z "${pool_id}" ]]; then
        return 1
    fi

    # Query leases and match by MAC
    local ip
    ip="$(curl -sk -X GET \
        -u "${NSX_USERNAME}:${NSX_PASSWORD}" \
        -H "Content-Type: application/json" \
        "${NSX_MANAGER_URL}/api/v1/dhcp/servers/${dhcp_server_id}/leases?pool_id=${pool_id}&source=realtime" 2>/dev/null \
        | jq -r --arg mac "${mac}" '.leases[]? | select(.mac_address == $mac) | .ip_address // empty')"

    if [[ -n "${ip}" ]]; then
        echo "${ip}"
        return 0
    fi
    return 1
}

# Wait for a VM to be powered on and have an IP address
# Tries VMware Tools first, falls back to NSX DHCP lease lookup
# Prints the IP address on success
# Usage: wait_for_vm_running <name> [timeout]
wait_for_vm_running() {
    local name="$1"
    local max_wait="${2:-${VM_BOOT_TIMEOUT}}"
    local start_time
    start_time="$(date +%s)"
    local vm_path="${GOVC_FOLDER}/${name}"

    log_info "Waiting for VM to be running: ${name} (timeout: ${max_wait}s)"

    # Get MAC address for DHCP lookup
    local mac
    mac="$(get_vm_mac "${name}")"
    if [[ -n "${mac}" ]]; then
        log_debug "VM ${name}: MAC=${mac}"
    fi

    while true; do
        local elapsed=$(( $(date +%s) - start_time ))
        if (( elapsed >= max_wait )); then
            log_error "Timeout waiting for VM ${name} after ${max_wait}s"
            return 1
        fi

        local vm_json
        vm_json="$(govc vm.info -json "${vm_path}" 2>/dev/null)" || { sleep 5; continue; }

        local power_state
        power_state="$(echo "${vm_json}" | jq -r '.virtualMachines[0].runtime.powerState // empty')"
        if [[ "${power_state}" != "poweredOn" ]]; then
            log_debug "VM ${name}: powerState=${power_state}, waiting..."
            sleep 5
            continue
        fi

        # Try VMware Tools first
        local ip
        ip="$(echo "${vm_json}" | jq -r '.virtualMachines[0].guest.ipAddress // empty')"
        if [[ -n "${ip}" && "${ip}" != "null" ]]; then
            log_info "VM ${name} is running at ${ip} (via tools, elapsed: $(_format_duration ${elapsed}))"
            echo "${ip}"
            return 0
        fi

        # Fall back to NSX DHCP lease lookup
        if [[ -n "${mac}" && -n "${NSX_MANAGER_URL:-}" ]]; then
            ip="$(get_ip_from_dhcp "${mac}" 2>/dev/null)" || true
            if [[ -n "${ip}" ]]; then
                log_info "VM ${name} is running at ${ip} (via DHCP lease, elapsed: $(_format_duration ${elapsed}))"
                echo "${ip}"
                return 0
            fi
        fi

        log_debug "VM ${name}: no IP yet (tools or DHCP), waiting..."
        sleep 5
    done
}

# Wait for SSH to become available on a VM
# Usage: wait_for_ssh <ip> [timeout]
wait_for_ssh() {
    local ip="$1"
    local max_wait="${2:-${VM_SSH_TIMEOUT}}"
    local start_time
    start_time="$(date +%s)"

    log_info "Waiting for SSH on ${ip} (timeout: ${max_wait}s)"

    while true; do
        local elapsed=$(( $(date +%s) - start_time ))
        if (( elapsed >= max_wait )); then
            log_error "Timeout waiting for SSH on ${ip} after ${max_wait}s"
            return 1
        fi

        # shellcheck disable=SC2086
        if timeout 5 ssh -i "${SSH_KEY_PATH}" ${SSH_OPTS} -o ConnectTimeout=5 "${SSH_USER}@${ip}" true 2>/dev/null; then
            log_info "SSH available on ${ip} (elapsed: $(_format_duration ${elapsed}))"
            return 0
        fi

        sleep 5
    done
}

# Get a VM's IP address
# Usage: get_vm_ip <name>
get_vm_ip() {
    local name="$1"
    local vm_path="${GOVC_FOLDER}/${name}"
    govc vm.info -json "${vm_path}" 2>/dev/null | jq -r '.virtualMachines[0].guest.ipAddress // empty'
}

# ============================================================================
# fio Job Management
# ============================================================================

# Replace the fio job file on a running VM and restart the test
# Usage: replace_fio_job <ip> <vm_name> <fio_content>
replace_fio_job() {
    local ip="$1"
    local vm_name="$2"
    local fio_content="$3"

    log_info "Replacing fio job on ${vm_name} (${ip})"

    # Write new fio job file
    echo "${fio_content}" | ssh_vm "${ip}" "sudo tee /etc/fio/job.fio > /dev/null"

    # Reset the test
    ssh_vm "${ip}" "sudo rm -f ${FIO_TEST_DIR}/fio-output.json"
}

# Restart the fio systemd service
# Usage: restart_fio_service <ip> <vm_name>
restart_fio_service() {
    local ip="$1"
    local vm_name="$2"

    log_info "Restarting fio service on ${vm_name} (${ip})"
    ssh_vm "${ip}" "sudo systemctl restart perf-test.service"
}

# ============================================================================
# Result Collection
# ============================================================================

# Collect fio results and sysinfo from a VM
# Usage: collect_vm_results <ip> <vm_name> <output_dir>
collect_vm_results() {
    local ip="$1"
    local vm_name="$2"
    local output_dir="$3"

    mkdir -p "${output_dir}"

    log_info "Collecting results from ${vm_name} (${ip})"

    # Collect fio JSON output
    local fio_output="${output_dir}/fio-output.json"
    ssh_vm_timeout 60 "${ip}" "cat ${FIO_TEST_DIR}/fio-output.json" > "${fio_output}" 2>/dev/null || {
        log_warn "No fio output found on ${vm_name}"
        return 1
    }

    # Validate JSON
    if ! jq empty "${fio_output}" 2>/dev/null; then
        log_warn "Invalid fio JSON from ${vm_name}"
        return 1
    fi

    # Collect system info
    local sysinfo="${output_dir}/sysinfo.txt"
    {
        echo "=== Hostname ==="
        ssh_vm "${ip}" "hostname" 2>/dev/null || echo "unknown"
        echo ""
        echo "=== CPU ==="
        ssh_vm "${ip}" "lscpu | head -20" 2>/dev/null || echo "unavailable"
        echo ""
        echo "=== Memory ==="
        ssh_vm "${ip}" "free -h" 2>/dev/null || echo "unavailable"
        echo ""
        echo "=== Block Devices ==="
        ssh_vm "${ip}" "lsblk" 2>/dev/null || echo "unavailable"
        echo ""
        echo "=== Disk Mounts ==="
        ssh_vm "${ip}" "df -h" 2>/dev/null || echo "unavailable"
    } > "${sysinfo}" 2>/dev/null

    log_info "Results collected from ${vm_name}"
}

# ============================================================================
# VM Cleanup
# ============================================================================

# Delete a test VM (power off + destroy)
# Usage: delete_test_vm <name>
delete_test_vm() {
    local name="$1"
    local vm_path="${GOVC_FOLDER}/${name}"

    log_info "Deleting VM: ${name}"

    # Power off (force, ignore errors if already off)
    govc vm.power -off=true -force=true "${vm_path}" 2>/dev/null || true

    # Wait briefly for power off
    sleep 2

    # Destroy
    if govc vm.destroy "${vm_path}" 2>/dev/null; then
        log_info "VM destroyed: ${name}"
    else
        log_warn "Failed to destroy VM: ${name} (may already be deleted)"
    fi
}

# ============================================================================
# Storage Target Helpers
# ============================================================================

# Storage targets file format (one per line):
# target_name:datastore_name:policy_name_or_nfs:type(vsan|nfs)
STORAGE_TARGETS_FILE="${RESULTS_DIR}/storage-targets.txt"

# Get the datastore for a storage target
# Usage: get_datastore_for_target <target_name>
get_datastore_for_target() {
    local target_name="$1"
    grep "^${target_name}:" "${STORAGE_TARGETS_FILE}" | cut -d: -f2
}

# Get the policy for a storage target (empty for NFS)
# Usage: get_policy_for_target <target_name>
get_policy_for_target() {
    local target_name="$1"
    local policy
    policy="$(grep "^${target_name}:" "${STORAGE_TARGETS_FILE}" | cut -d: -f3)"
    [[ "${policy}" == "nfs" ]] && echo "" || echo "${policy}"
}

# Get the type (vsan or nfs) for a storage target
# Usage: get_type_for_target <target_name>
get_type_for_target() {
    local target_name="$1"
    grep "^${target_name}:" "${STORAGE_TARGETS_FILE}" | cut -d: -f4
}

# List all storage target names
# Usage: get_all_storage_targets
get_all_storage_targets() {
    if [[ ! -f "${STORAGE_TARGETS_FILE}" ]]; then
        log_error "Storage targets file not found: ${STORAGE_TARGETS_FILE}"
        log_error "Run 03-discover-storage.sh first"
        return 1
    fi
    cut -d: -f1 "${STORAGE_TARGETS_FILE}"
}

# ============================================================================
# VM Name Generation
# ============================================================================

# Generate a unique VM name for a test
# Usage: generate_vm_name <target> <profile> <block_size> <disk_size> <concurrency>
generate_vm_name() {
    local target="$1"
    local profile="$2"
    local block_size="$3"
    local disk_size="$4"
    local concurrency="$5"

    # Remove .fio extension
    profile="${profile%.fio}"

    echo "perf-${target}-${profile}-${block_size}-${disk_size}g-j${concurrency}"
}
