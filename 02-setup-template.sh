#!/usr/bin/env bash
# 02-setup-template.sh — Download Fedora Cloud qcow2, convert to VMDK, and create VM template
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/00-config.sh"
source "${LIB_DIR}/vm-helpers.sh"

# ============================================================================
# Template Provisioning
# ============================================================================

# Packages to pre-install in the template so test VMs work on isolated networks
TEMPLATE_PACKAGES="fio jq sysstat"

# Boot the template VM, install packages, then shut down.
# Requires the NSX segment to have DNS and outbound SNAT configured.
_provision_template() {
    local datastore="$1"
    local vm_path="${GOVC_FOLDER}/${VM_TEMPLATE_NAME}"

    # Create minimal cloud-init seed ISO for provisioning
    local tmpdir
    tmpdir="$(mktemp -d)"
    local cidata="${tmpdir}/cidata"
    mkdir -p "${cidata}"

    cat > "${cidata}/meta-data" <<EOF
instance-id: ${VM_TEMPLATE_NAME}-provision
local-hostname: ${VM_TEMPLATE_NAME}
EOF

    ensure_ssh_key
    cat > "${cidata}/user-data" <<EOF
#cloud-config
package_update: true
packages:
$(for pkg in ${TEMPLATE_PACKAGES}; do echo "  - ${pkg}"; done)
users:
  - name: fedora
    sudo: ALL=(ALL) NOPASSWD:ALL
    shell: /bin/bash
    ssh_authorized_keys:
      - ${SSH_PUB_KEY}
power_state:
  mode: poweroff
  message: "Provisioning complete"
  timeout: 600
  condition: true
EOF

    local iso_path="${tmpdir}/provision-seed.iso"
    hdiutil makehybrid -iso -joliet -default-volume-name cidata \
        -o "${iso_path}" "${cidata}" >/dev/null 2>&1 || {
        log_error "Failed to create provisioning seed ISO"
        rm -rf "${tmpdir}"
        return 1
    }

    # Upload ISO and attach CDROM
    local ds_iso="${VM_TEMPLATE_NAME}/provision-seed.iso"
    govc datastore.mkdir -ds "${datastore}" "${VM_TEMPLATE_NAME}" 2>/dev/null || true
    govc datastore.upload -ds "${datastore}" "${iso_path}" "${ds_iso}" 2>/dev/null
    rm -rf "${tmpdir}"

    local cdrom_dev
    cdrom_dev="$(govc device.cdrom.add -vm "${vm_path}")"
    govc device.cdrom.insert -vm "${vm_path}" -ds "${datastore}" -device "${cdrom_dev}" "${ds_iso}"

    # Power on and wait for provisioning (cloud-init will poweroff when done)
    log_info "Booting template VM for package installation..."
    govc vm.power -on=true "${vm_path}"

    # Wait for VM to get an IP
    local ip
    ip="$(wait_for_vm_running "${VM_TEMPLATE_NAME}" 300)" || {
        log_error "Template VM failed to boot for provisioning"
        govc vm.power -off=true -force=true "${vm_path}" 2>/dev/null || true
        return 1
    }

    # Wait for SSH, then monitor provisioning
    wait_for_ssh "${ip}" 300 || {
        log_error "SSH not available on template VM"
        govc vm.power -off=true -force=true "${vm_path}" 2>/dev/null || true
        return 1
    }

    log_info "Template VM reachable at ${ip}, waiting for package installation..."

    # Wait for cloud-init to finish and VM to power off
    local waited=0
    local max_wait=600
    while (( waited < max_wait )); do
        local power
        power="$(govc vm.info -json "${vm_path}" 2>/dev/null | jq -r '.virtualMachines[0].runtime.powerState')"
        if [[ "${power}" == "poweredOff" ]]; then
            log_info "Template VM powered off — provisioning complete"
            break
        fi
        sleep 10
        waited=$(( waited + 10 ))
        if (( waited % 60 == 0 )); then
            log_info "Provisioning... (${waited}s elapsed)"
        fi
    done

    if (( waited >= max_wait )); then
        log_warn "Timed out waiting for provisioning; forcing power off"
        govc vm.power -off=true -force=true "${vm_path}" 2>/dev/null || true
        sleep 5
    fi

    # Clean up: remove CDROM device and ISO
    govc device.remove -vm "${vm_path}" "${cdrom_dev}" 2>/dev/null || true
    govc datastore.rm -ds "${datastore}" "${ds_iso}" 2>/dev/null || true

    # Verify packages were installed
    log_info "Provisioning step complete"
}

# ============================================================================
# Main
# ============================================================================

main() {
    log_info "=== Phase 1: Setup VM Template ==="

    # Verify dependencies
    if ! command -v qemu-img &>/dev/null; then
        log_error "qemu-img is not installed or not in PATH"
        log_error "Install with: brew install qemu (macOS) or dnf install qemu-img (Fedora)"
        return 1
    fi

    # Verify govc connectivity
    verify_govc_connection

    # Check if template already exists
    local existing
    existing="$(govc find -type m -name "${VM_TEMPLATE_NAME}" 2>/dev/null || true)"
    if [[ -n "${existing}" ]]; then
        log_info "Template already exists: ${existing}"
        log_info "To recreate, delete it first: govc vm.destroy ${VM_TEMPLATE_NAME}"
        return 0
    fi

    # Determine template datastore
    local template_ds="${VM_TEMPLATE_DATASTORE}"
    if [[ -z "${template_ds}" ]]; then
        # Use first available datastore
        template_ds="$(govc datastore.info -json 2>/dev/null | jq -r '.datastores[0].summary.name // empty')"
        if [[ -z "${template_ds}" ]]; then
            log_error "No datastores found. Set VM_TEMPLATE_DATASTORE in config."
            return 1
        fi
        log_info "Using datastore for template: ${template_ds}"
    fi

    # Download qcow2 if not cached locally
    local image_file="${SCRIPT_DIR}/$(basename "${FEDORA_IMAGE_URL}")"
    if [[ -f "${image_file}" ]]; then
        # Validate cached file is a real image (> 1MB)
        local cached_size
        cached_size="$(wc -c < "${image_file}" | tr -d ' ')"
        if (( cached_size < 1048576 )); then
            log_warn "Cached image is only ${cached_size} bytes — removing and re-downloading"
            rm -f "${image_file}"
        else
            log_info "Using cached image: ${image_file} ($(du -h "${image_file}" | cut -f1))"
        fi
    fi
    if [[ ! -f "${image_file}" ]]; then
        log_info "Downloading Fedora Cloud image..."
        log_info "URL: ${FEDORA_IMAGE_URL}"
        if ! curl -L -f --retry 3 -o "${image_file}" "${FEDORA_IMAGE_URL}"; then
            log_error "Failed to download image"
            rm -f "${image_file}"
            return 1
        fi
        local dl_size
        dl_size="$(wc -c < "${image_file}" | tr -d ' ')"
        if (( dl_size < 1048576 )); then
            log_error "Downloaded file is only ${dl_size} bytes — not a valid image"
            rm -f "${image_file}"
            return 1
        fi
        log_info "Downloaded: ${image_file} ($(du -h "${image_file}" | cut -f1))"
    fi

    # Convert qcow2 to streamOptimized VMDK
    local vmdk_file="${image_file%.qcow2}.vmdk"
    if [[ -f "${vmdk_file}" && "${vmdk_file}" -nt "${image_file}" ]]; then
        log_info "Using cached VMDK: ${vmdk_file} ($(du -h "${vmdk_file}" | cut -f1))"
    else
        log_info "Converting qcow2 to streamOptimized VMDK..."
        if ! qemu-img convert -p -O vmdk -o subformat=streamOptimized "${image_file}" "${vmdk_file}"; then
            log_error "Failed to convert qcow2 to VMDK"
            rm -f "${vmdk_file}"
            return 1
        fi
        log_info "Converted: ${vmdk_file} ($(du -h "${vmdk_file}" | cut -f1))"
    fi

    # Create VM folder
    log_info "Ensuring VM folder exists: vm/${GOVC_FOLDER}"
    govc folder.create "vm/${GOVC_FOLDER}" 2>/dev/null || true

    # Upload VMDK to datastore
    # Note: govc import.vmdk places the VMDK at the datastore root under <name>/<name>.vmdk
    # The -folder flag controls the vSphere VM folder, not the datastore path
    local vmdk_name
    vmdk_name="$(basename "${vmdk_file}" .vmdk)"
    if govc datastore.ls -ds "${template_ds}" "${vmdk_name}" &>/dev/null; then
        log_info "VMDK already exists on datastore [${template_ds}] ${vmdk_name}/ — skipping upload"
    else
        log_info "Uploading VMDK to datastore [${template_ds}] ${vmdk_name}/..."
        if ! govc import.vmdk -ds "${template_ds}" -folder "${GOVC_FOLDER}" "${vmdk_file}"; then
            log_error "Failed to upload VMDK to datastore"
            return 1
        fi
        log_info "VMDK uploaded successfully"
    fi

    # Create VM with the uploaded VMDK as boot disk
    local datastore_vmdk_path="${vmdk_name}/${vmdk_name}.vmdk"
    log_info "Creating VM: ${VM_TEMPLATE_NAME}"

    local create_args=(
        -on=false
        -ds "${template_ds}"
        -folder "${GOVC_FOLDER}"
        -g fedora64Guest
        -firmware efi
        -c 2
        -m 2048
        -net.adapter vmxnet3
        -disk.controller pvscsi
        -disk="${datastore_vmdk_path}"
        -link=false
    )

    if [[ -n "${GOVC_NETWORK}" ]]; then
        create_args+=(-net "${GOVC_NETWORK}")
    fi

    if [[ -n "${GOVC_RESOURCE_POOL}" ]]; then
        create_args+=(-pool "${GOVC_RESOURCE_POOL}")
    fi

    if ! govc vm.create "${create_args[@]}" "${VM_TEMPLATE_NAME}"; then
        log_error "Failed to create VM"
        return 1
    fi

    log_info "VM created successfully"

    # Provision: boot VM to install packages, then shut down
    log_info "Provisioning template VM with required packages..."
    _provision_template "${template_ds}"

    # Mark as template
    log_info "Marking VM as template..."
    govc vm.markastemplate "${GOVC_FOLDER}/${VM_TEMPLATE_NAME}"

    # Verify
    local verify
    verify="$(govc find -type m -name "${VM_TEMPLATE_NAME}" 2>/dev/null || true)"
    if [[ -n "${verify}" ]]; then
        log_info "Template created successfully: ${verify}"
    else
        log_error "Template verification failed"
        return 1
    fi

    log_info "=== Template setup complete ==="
}

main "$@"
