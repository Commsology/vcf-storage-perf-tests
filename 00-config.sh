#!/usr/bin/env bash
# 00-config.sh — Central configuration for VCF storage performance tests
# Source this file before running any other script.

set -euo pipefail

# ============================================================================
# govc Environment
# ============================================================================
# These can be overridden via environment variables or .env file
export GOVC_URL="${GOVC_URL:-}"
export GOVC_USERNAME="${GOVC_USERNAME:-}"
export GOVC_PASSWORD="${GOVC_PASSWORD:-}"
export GOVC_INSECURE="${GOVC_INSECURE:-true}"
export GOVC_DATACENTER="${GOVC_DATACENTER:-}"
export GOVC_CLUSTER="${GOVC_CLUSTER:-}"
export GOVC_RESOURCE_POOL="${GOVC_RESOURCE_POOL:-}"
export GOVC_NETWORK="${GOVC_NETWORK:-}"
export GOVC_FOLDER="${GOVC_FOLDER:-perf-test}"

# ============================================================================
# NSX-T Configuration
# ============================================================================
export NSX_MANAGER_URL="${NSX_MANAGER_URL:-}"
export NSX_USERNAME="${NSX_USERNAME:-}"
export NSX_PASSWORD="${NSX_PASSWORD:-}"
export NSX_T0_GATEWAY="${NSX_T0_GATEWAY:-}"
export NSX_TRANSPORT_ZONE="${NSX_TRANSPORT_ZONE:-}"
export NSX_SUBNET_CIDR="${NSX_SUBNET_CIDR:-}"
export NSX_GATEWAY_IP="${NSX_GATEWAY_IP:-}"
export NSX_DHCP_RANGE_START="${NSX_DHCP_RANGE_START:-}"
export NSX_DHCP_RANGE_END="${NSX_DHCP_RANGE_END:-}"
NSX_SNAT_IP="${NSX_SNAT_IP:-}"
NSX_REALIZATION_TIMEOUT="${NSX_REALIZATION_TIMEOUT:-120}"

# ============================================================================
# Template Configuration
# ============================================================================
FEDORA_IMAGE_URL="${FEDORA_IMAGE_URL:-https://dl.fedoraproject.org/pub/fedora/linux/releases/43/Cloud/x86_64/images/Fedora-Cloud-Base-Generic-43-1.6.x86_64.qcow2}"
VM_TEMPLATE_NAME="${VM_TEMPLATE_NAME:-fedora-cloud-template}"
VM_TEMPLATE_DATASTORE="${VM_TEMPLATE_DATASTORE:-}"

# ============================================================================
# vSAN Storage Policies — Auto-discovered
# ============================================================================
# vSAN storage policies are auto-discovered by 03-discover-storage.sh via
# govc storage.policy.info -json (SPBM capability introspection).
# The script classifies each policy by RAID type and FTT, skips non-vSAN /
# stretched / FTT=0 policies, and filters by available host count.
# No hardcoded policy list is needed.
#
# Minimum hosts per RAID/FTT (reference only — enforced in discovery):
#   RAID1 FTT=1: 3    RAID5 FTT=1: 4
#   RAID1 FTT=2: 5    RAID6 FTT=2: 6

# ============================================================================
# NFS Configuration
# ============================================================================
# Substring pattern to filter NFS datastores (e.g., "endurance" or "nfs")
NFS_DATASTORE_PATTERN="${NFS_DATASTORE_PATTERN:-}"

# IBM Cloud API key for resolving NFS Endurance IOPS tiers via SoftLayer API
# If set, 03-discover-storage.sh will query ibmcloud sl file volume-list to map
# NFS datastores to their actual IOPS/GB tier (0.25, 2, 4, or 10).
IBMCLOUD_API_KEY="${IBMCLOUD_API_KEY:-}"

# Manual NFS IOPS/GB tier overrides (semicolon-separated label=tier pairs)
# Used when IBM Cloud API is unavailable or auto-detection fails.
# Example: NFS_IOPS_TIERS="workload-share-x1ydq=4;workload-share-3hq5c=2"
NFS_IOPS_TIERS="${NFS_IOPS_TIERS:-}"

# ============================================================================
# VM Sizing
# ============================================================================
# Format: "label:vcpu:memory_mb"
VM_SIZES=(
    "small:2:4096"
    "medium:4:8192"
    "large:8:16384"
)

# Default VM size for tests (label from VM_SIZES)
DEFAULT_VM_SIZE="${DEFAULT_VM_SIZE:-medium}"

# ============================================================================
# Test Matrix
# ============================================================================
# Disk sizes in GB
DISK_SIZES=("150")

# Concurrency levels (number of fio jobs)
CONCURRENCY_LEVELS=("4")

# fio profile files (basename, without path)
FIO_PROFILES=(
    "sequential-rw.fio"
    "random-rw.fio"
    "mixed-70-30.fio"
    "db-oltp.fio"
    "app-server.fio"
    "data-pipeline.fio"
)

# Block sizes (used for profiles that support variable block sizes)
FIO_BLOCK_SIZES=("4k" "64k" "1m")

# ============================================================================
# fio Parameters
# ============================================================================
FIO_RUNTIME="${FIO_RUNTIME:-60s}"
FIO_RAMP_TIME="${FIO_RAMP_TIME:-10s}"
FIO_IODEPTH="${FIO_IODEPTH:-32}"
FIO_NUMJOBS="${FIO_NUMJOBS:-4}"
FIO_TEST_FILE_SIZE="${FIO_TEST_FILE_SIZE:-4G}"
FIO_TEST_DIR="${FIO_TEST_DIR:-/mnt/testdata}"

# Sync barrier — all VMs in a parallel batch wait until a shared wall-clock
# epoch (now + SYNC_BARRIER_SECS) before starting fio. Eliminates the
# first-mover penalty where one VM measures alone for 30+ seconds.
# Must exceed worst-case VM boot + prefill time; VMware boot ≈ 90-120s,
# prefill of a 4G file ≈ 5-30s depending on backend.
SYNC_BARRIER_SECS="${SYNC_BARRIER_SECS:-240}"

# ============================================================================
# Quick / Overview Mode Overrides
# ============================================================================
QUICK_DISK_SIZES=("150")
QUICK_FIO_PROFILES=("random-rw.fio")
QUICK_FIO_BLOCK_SIZES=("4k")
QUICK_CONCURRENCY_LEVELS=("4")
QUICK_FIO_RUNTIME="30s"

OVERVIEW_DISK_SIZES=("150")
OVERVIEW_FIO_PROFILES=("sequential-rw.fio" "random-rw.fio" "db-oltp.fio")
OVERVIEW_FIO_BLOCK_SIZES=("4k" "64k")
OVERVIEW_CONCURRENCY_LEVELS=("4")
OVERVIEW_FIO_RUNTIME="60s"

RANK_DISK_SIZES=("150")
RANK_FIO_PROFILES=("random-rw.fio" "sequential-rw.fio" "mixed-70-30.fio")
RANK_FIO_BLOCK_SIZES=("4k" "1m")
RANK_CONCURRENCY_LEVELS=("1")
RANK_FIO_RUNTIME="60s"

# ============================================================================
# Scale-Test Mode
# ============================================================================
# Capacity-planning mode: ramp VM count until aggregate write-p99 latency
# breaches an SLA. Doubling phase finds the order of magnitude, then a
# backfill phase pins the ceiling between the last passing and first
# failing VM count.
SCALE_RATE_IOPS="${SCALE_RATE_IOPS:-500}"         # per-VM IOPS cap (mixed-70-30-rated)
SCALE_LATENCY_SLA_MS="${SCALE_LATENCY_SLA_MS:-5}" # aggregate write-p99 SLA in ms
SCALE_VM_COUNTS=(1 2 4 8 16 32 64)                # doubling ladder
SCALE_MAX_VMS="${SCALE_MAX_VMS:-64}"              # hard ceiling
SCALE_VM_BATCH_SIZE="${SCALE_VM_BATCH_SIZE:-6}"   # parallel clones per wave
SCALE_FIO_RUNTIME="${SCALE_FIO_RUNTIME:-60s}"
SCALE_FIO_RAMP_TIME="${SCALE_FIO_RAMP_TIME:-10s}"
SCALE_FIO_FILE_SIZE="${SCALE_FIO_FILE_SIZE:-10G}"
SCALE_FIO_BLOCK_SIZE="${SCALE_FIO_BLOCK_SIZE:-4k}"
SCALE_FIO_IODEPTH="${SCALE_FIO_IODEPTH:-32}"
SCALE_DISK_SIZE="${SCALE_DISK_SIZE:-150}"
SCALE_BACKFILL_STEPS="${SCALE_BACKFILL_STEPS:-2}" # linear steps between last-pass and first-fail

# ============================================================================
# Timeouts (seconds)
# ============================================================================
VM_CLONE_TIMEOUT="${VM_CLONE_TIMEOUT:-600}"
VM_BOOT_TIMEOUT="${VM_BOOT_TIMEOUT:-300}"
VMTOOLS_TIMEOUT="${VMTOOLS_TIMEOUT:-300}"
VM_SSH_TIMEOUT="${VM_SSH_TIMEOUT:-300}"
FIO_COMPLETION_TIMEOUT="${FIO_COMPLETION_TIMEOUT:-1800}"

# ============================================================================
# Parallel Execution
# ============================================================================
DEFAULT_PARALLEL="${DEFAULT_PARALLEL:-1}"
MAX_PARALLEL="${MAX_PARALLEL:-1}"

# ============================================================================
# SSH Configuration
# ============================================================================
SSH_KEY_PATH="${SSH_KEY_PATH:-${PWD}/ssh-key}"
SSH_USER="${SSH_USER:-fedora}"
SSH_OPTS="-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o BatchMode=yes -o LogLevel=ERROR -o IdentitiesOnly=yes"

# ============================================================================
# Output Directories
# ============================================================================
# Base results directory (top-level, persists across runs)
RESULTS_BASE_DIR="${RESULTS_BASE_DIR:-${PWD}/results}"

# Run ID: set by run-all.sh or --run flag; empty = auto-detect latest
RUN_ID="${RUN_ID:-}"

if [[ -n "${RUN_ID}" ]]; then
    RESULTS_DIR="${RESULTS_BASE_DIR}/runs/${RUN_ID}"
elif [[ -z "${RESULTS_DIR:-}" ]]; then
    if [[ -L "${RESULTS_BASE_DIR}/latest" ]]; then
        RESULTS_DIR="$(cd "${RESULTS_BASE_DIR}/latest" 2>/dev/null && pwd -P)"
    else
        RESULTS_DIR="${RESULTS_BASE_DIR}"
    fi
fi

CHECKPOINT_FILE="${CHECKPOINT_FILE:-${RESULTS_DIR}/.checkpoint}"

# ============================================================================
# Notification (optional)
# ============================================================================
NOTIFY_WEBHOOK_URL="${NOTIFY_WEBHOOK_URL:-}"

# ============================================================================
# Debug
# ============================================================================
DEBUG="${DEBUG:-false}"

# ============================================================================
# Derived / Runtime Variables
# ============================================================================
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CLOUD_INIT_TEMPLATE="${SCRIPT_DIR}/cloud-init/fio-runner.yaml"
FIO_PROFILES_DIR="${SCRIPT_DIR}/fio-profiles"
LIB_DIR="${SCRIPT_DIR}/lib"

# ============================================================================
# Load .env file if present
# ============================================================================
if [[ -f "${SCRIPT_DIR}/.env" ]]; then
    # shellcheck disable=SC1091
    source "${SCRIPT_DIR}/.env"
fi

# Ensure https:// prefix on the NSX Manager URL, wherever it was set
if [[ -n "${NSX_MANAGER_URL}" && "${NSX_MANAGER_URL}" != https://* ]]; then
    NSX_MANAGER_URL="https://${NSX_MANAGER_URL}"
fi

# ============================================================================
# Load NSX State (overrides GOVC_NETWORK with segment name)
# ============================================================================
if [[ -f "${RESULTS_BASE_DIR:-.}/.nsx-state" ]]; then
    _seg="$(grep "^segment:" "${RESULTS_BASE_DIR:-.}/.nsx-state" | tail -1 | cut -d: -f2)"
    [[ -n "${_seg}" ]] && export GOVC_NETWORK="${_seg}"
    unset _seg
fi

# ============================================================================
# Connectivity Check
# ============================================================================
verify_govc_connection() {
    if ! command -v govc &>/dev/null; then
        echo "ERROR: govc is not installed or not in PATH" >&2
        return 1
    fi
    if [[ -z "${GOVC_URL}" ]]; then
        echo "ERROR: GOVC_URL is not set" >&2
        return 1
    fi
    if ! govc about &>/dev/null; then
        echo "ERROR: Cannot connect to vCenter at ${GOVC_URL}" >&2
        return 1
    fi
    echo "Connected to vCenter: $(govc about | grep -i name | head -1)"
}

# ============================================================================
# Host Count Detection
# ============================================================================
get_host_count() {
    local count
    count=$(govc find -type h 2>/dev/null | wc -l | tr -d ' ')
    echo "${count}"
}

# ============================================================================
# Config Summary
# ============================================================================
print_config_summary() {
    echo "============================================"
    echo "VCF Storage Performance Test Configuration"
    echo "============================================"
    echo "vCenter URL:     ${GOVC_URL}"
    echo "Datacenter:      ${GOVC_DATACENTER}"
    echo "Cluster:         ${GOVC_CLUSTER}"
    echo "Resource Pool:   ${GOVC_RESOURCE_POOL}"
    echo "Network:         ${GOVC_NETWORK}"
    echo "VM Folder:       ${GOVC_FOLDER}"
    echo "Template:        ${VM_TEMPLATE_NAME}"
    echo "--------------------------------------------"
    if [[ -n "${NSX_MANAGER_URL}" ]]; then
        echo "NSX Manager:     ${NSX_MANAGER_URL}"
        echo "NSX T0 Gateway:  ${NSX_T0_GATEWAY}"
        echo "NSX Subnet:      ${NSX_SUBNET_CIDR}"
        echo "NSX DHCP Range:  ${NSX_DHCP_RANGE_START} - ${NSX_DHCP_RANGE_END}"
        echo "--------------------------------------------"
    fi
    echo "vSAN Policies:   (auto-discovered)"
    echo "NFS Pattern:     ${NFS_DATASTORE_PATTERN:-<all>}"
    echo "VM Sizes:        ${#VM_SIZES[@]}"
    echo "Disk Sizes:      ${DISK_SIZES[*]}"
    echo "FIO Profiles:    ${#FIO_PROFILES[@]}"
    echo "Block Sizes:     ${FIO_BLOCK_SIZES[*]}"
    echo "Concurrency:     ${CONCURRENCY_LEVELS[*]}"
    echo "FIO Runtime:     ${FIO_RUNTIME}"
    echo "Parallel VMs:    ${DEFAULT_PARALLEL} (max ${MAX_PARALLEL})"
    if [[ -n "${RUN_ID}" ]]; then
        echo "Run ID:          ${RUN_ID}"
    fi
    echo "Results Dir:     ${RESULTS_DIR}"
    echo "============================================"
}

# If sourced directly (not by another script), verify and print
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    verify_govc_connection
    echo ""
    echo "ESXi Hosts: $(get_host_count)"
    echo ""
    print_config_summary
fi
