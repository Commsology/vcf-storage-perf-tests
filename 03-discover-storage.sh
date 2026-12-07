#!/usr/bin/env bash
# 03-discover-storage.sh — Discover vSAN policies + NFS datastores → storage-targets.txt
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/00-config.sh"
source "${LIB_DIR}/vm-helpers.sh"

# ============================================================================
# Discovery Functions
# ============================================================================

# Discover vSAN datastores and auto-discover testable storage policies
# by introspecting SPBM capabilities via govc storage.policy.info -json.
# Classifies each policy by RAID type (from replicaPreference) and FTT
# (from hostFailuresToTolerate), skips non-vSAN / stretched / FTT=0,
# and filters by available host count.
discover_vsan_targets() {
    local host_count="$1"

    log_info "Discovering vSAN storage targets via policy capability introspection..."

    # ── Find vSAN datastores ──────────────────────────────────────────────
    local ds_json
    ds_json="$(govc datastore.info -json 2>/dev/null)" || {
        log_warn "Failed to query datastores"
        return 0
    }

    local vsan_datastores
    vsan_datastores="$(echo "${ds_json}" | jq -r '
        .datastores[]
        | select(.summary.type == "vsan")
        | .summary.name
    ')" || true

    if [[ -z "${vsan_datastores}" ]]; then
        log_warn "No vSAN datastores found"
        return 0
    fi

    log_info "Found vSAN datastores:"
    while IFS= read -r ds; do
        log_info "  - ${ds}"
    done <<< "${vsan_datastores}"

    local vsan_ds
    vsan_ds="$(echo "${vsan_datastores}" | head -1)"

    # ── Check for KMS (Key Management Server) ──────────────────────────────
    local kms_available="false"
    if govc kms.ls 2>/dev/null | grep -q .; then
        kms_available="true"
        log_info "KMS key provider detected — encryption policies will be included"
    else
        log_info "No KMS key provider configured — encryption policies will be skipped"
    fi

    # ── Query full storage policy capabilities ────────────────────────────
    local policies_json
    policies_json="$(govc storage.policy.info -json 2>/dev/null)" || {
        log_warn "Failed to query storage policy capabilities"
        return 0
    }

    if [[ -z "${policies_json}" ]]; then
        log_warn "Empty storage policy response"
        return 0
    fi

    # Log all available policy names
    # govc storage.policy.info -json wraps each policy in {profile: {...}, compliantVM, ...}
    local all_names
    all_names="$(echo "${policies_json}" | jq -r '
        (.policies // .profiles // .Profiles // [])[]
        | (.profile.name // .name) // empty
    ' 2>/dev/null)" || true

    log_info "Available storage policies:"
    if [[ -n "${all_names}" ]]; then
        while IFS= read -r p; do
            log_info "  - ${p}"
        done <<< "${all_names}"
    else
        log_warn "  (unable to parse policy names)"
    fi

    # ── Extract and classify vSAN-capable policies ────────────────────────
    # Uses jq to introspect SPBM capabilities in each policy's sub-profiles.
    # Output: TSV lines — name \t raid \t ftt \t prov \t min_hosts
    local classified
    classified="$(echo "${policies_json}" | jq -r '
        # Handle varying top-level structure from different govc versions
        # govc wraps each policy in {profile: {...}, compliantVM, ...}
        [(.policies // .profiles // .Profiles // [])[] |
         (.profile // .)] as $profiles |

        # Helper: unwrap govc values that may be {_typeName, _value} or plain
        def unwrap: if type == "object" and has("_value") then ._value else . end;

        # Helper: coerce to number safely
        def to_num: unwrap | if type == "number" then . elif type == "string" then (tonumber? // 0) else 0 end;

        # Helper: coerce to string safely
        def to_str: unwrap | if type == "string" then . else tostring end;

        [ $profiles[] |
          .name as $name |
          # Collect VSAN-namespace capabilities from sub-profiles
          [
            (.constraints.subProfiles // [])[] |
            (.capability // [])[] |
            select((.id.namespace // "") == "VSAN") |
            { key: .id.id,
              value: ((.constraint // [])[0] | (.propertyInstance // [])[0] | .value) }
          ] as $raw_caps |

          # Detect encryption IO filter (com.vmware.storageprofile.dataservice namespace)
          ([
            (.constraints.subProfiles // [])[] |
            (.capability // [])[] |
            select((.id.namespace // "") == "com.vmware.storageprofile.dataservice")
          ] | length > 0) as $has_encryption |

          # Build capability map
          ($raw_caps | from_entries) as $caps |

          # Must have vSAN capabilities with FTT defined
          select($raw_caps | length > 0) |
          select($caps.hostFailuresToTolerate != null) |

          ($caps.hostFailuresToTolerate | to_num) as $ftt |
          ($caps.subFailuresToTolerate // null) as $sub_ftt_raw |
          ($caps.replicaPreference // "" | to_str) as $pref |
          ($caps.proportionalCapacity // 0 | to_num) as $prop |

          # Skip FTT=0 (single-node, no redundancy)
          select($ftt > 0) |

          # Skip stretched cluster policies (have subFailuresToTolerate)
          select($sub_ftt_raw == null) |

          # Classify RAID type from replicaPreference
          (if ($pref | test("[Mm]irror")) then "raid1"
           elif $ftt == 2 then "raid6"
           else "raid5" end) as $raid |

          # Classify provisioning
          (if $prop >= 50 then "thick" else "thin" end) as $prov |

          # Minimum host count for this RAID/FTT combo
          (if $raid == "raid1" and $ftt <= 1 then 3
           elif $raid == "raid1" and $ftt >= 2 then 5
           elif $raid == "raid5" then 4
           elif $raid == "raid6" then 6
           else 3 end) as $min_hosts |

          "\($name)\t\($raid)\t\($ftt)\t\($prov)\t\($min_hosts)\t\($has_encryption)"
        ] | .[]
    ' 2>/dev/null)" || true

    if [[ -z "${classified}" ]]; then
        log_warn "No vSAN policies found via capability introspection"
        if [[ "${DEBUG}" == "true" ]]; then
            log_debug "Raw policy JSON (first 2000 chars):"
            echo "${policies_json}" | head -c 2000 >&2
        fi
        return 0
    fi

    # ── Filter by host count and generate storage targets ─────────────────
    local target_count=0

    while IFS=$'\t' read -r policy_name raid ftt prov min_hosts has_encryption; do
        [[ -z "${policy_name}" ]] && continue

        # Skip encryption policies when no KMS is configured
        if [[ "${has_encryption}" == "true" && "${kms_available}" == "false" ]]; then
            log_warn "Skipping ${policy_name}: requires encryption (no KMS key provider configured)"
            continue
        fi

        # Filter by available host count
        if (( host_count < min_hosts )); then
            log_warn "Skipping ${policy_name}: ${raid} FTT=${ftt} requires ${min_hosts} hosts, have ${host_count}"
            continue
        fi

        # Generate label: {raid}-ftt{n}[-thick]
        local label="${raid}-ftt${ftt}"
        [[ "${prov}" == "thick" ]] && label="${label}-thick"

        # Ensure label uniqueness — append a suffix derived from the policy name
        if grep -q "^${label}:" "${STORAGE_TARGETS_FILE}" 2>/dev/null; then
            local suffix
            suffix="$(echo "${policy_name}" | tr '[:upper:]' '[:lower:]' \
                | sed -E 's/(management|storage|policy|default|vsan|esa)//g' \
                | sed 's/[^a-z0-9]/-/g' | sed 's/--*/-/g' | sed 's/^-//;s/-$//')"
            [[ -z "${suffix}" ]] && suffix="alt"
            label="${label}-${suffix}"
        fi

        echo "${label}:${vsan_ds}:${policy_name}:vsan" >> "${STORAGE_TARGETS_FILE}"
        target_count=$(( target_count + 1 ))
        log_info "Added vSAN target: ${label} → ${vsan_ds} (policy: ${policy_name}, ${raid} FTT=${ftt} ${prov})"
    done <<< "${classified}"

    log_info "Discovered ${target_count} vSAN targets"
}

# Discover NFS datastores
discover_nfs_targets() {
    log_info "Discovering NFS storage targets..."

    local ds_json
    ds_json="$(govc datastore.info -json 2>/dev/null)" || {
        log_warn "Failed to query datastores"
        return 0
    }

    # Filter for NFS and NFS41 type datastores
    local nfs_datastores
    nfs_datastores="$(echo "${ds_json}" | jq -r '
        .datastores[]
        | select(.summary.type == "NFS" or .summary.type == "NFS41" or .summary.type == "nfs" or .summary.type == "nfs41")
        | .summary.name
    ')" || true

    if [[ -z "${nfs_datastores}" ]]; then
        log_warn "No NFS datastores found"
        return 0
    fi

    # Apply pattern filter if configured
    if [[ -n "${NFS_DATASTORE_PATTERN}" ]]; then
        nfs_datastores="$(echo "${nfs_datastores}" | grep -i "${NFS_DATASTORE_PATTERN}" || true)"
        if [[ -z "${nfs_datastores}" ]]; then
            log_warn "No NFS datastores matching pattern: ${NFS_DATASTORE_PATTERN}"
            return 0
        fi
    fi

    local target_count=0
    while IFS= read -r ds_name; do
        [[ -z "${ds_name}" ]] && continue

        # Generate a label from the datastore name
        local label
        label="$(echo "${ds_name}" | tr '[:upper:]' '[:lower:]' | sed 's/[^a-z0-9-]/-/g' | sed 's/--*/-/g' | sed 's/^-//;s/-$//')"

        echo "${label}:${ds_name}:nfs:nfs" >> "${STORAGE_TARGETS_FILE}"
        target_count=$(( target_count + 1 ))
        log_info "Added NFS target: ${label} → ${ds_name}"
    done <<< "${nfs_datastores}"

    log_info "Discovered ${target_count} NFS targets"
}

# Resolve NFS datastore IOPS tiers via IBM Cloud SoftLayer API
# Matches govc datastore remoteHost to ibmcloud sl file volume ip_addr,
# then computes tier = IOPs / capacity_gb → nearest standard tier.
# Writes results to ${RESULTS_DIR}/.nfs-tiers as key=value pairs.
resolve_nfs_tiers() {
    local nfs_tiers_file="${RESULTS_DIR}/.nfs-tiers"

    # Check prerequisites
    if [[ -z "${IBMCLOUD_API_KEY:-}" ]]; then
        log_info "IBMCLOUD_API_KEY not set — skipping NFS IOPS tier resolution"
        return 0
    fi

    if ! command -v ibmcloud &>/dev/null; then
        log_warn "ibmcloud CLI not found — skipping NFS IOPS tier resolution"
        return 0
    fi

    # Collect NFS targets from storage-targets.txt
    local nfs_targets
    nfs_targets="$(grep ':nfs$' "${STORAGE_TARGETS_FILE}" 2>/dev/null || true)"
    if [[ -z "${nfs_targets}" ]]; then
        log_info "No NFS targets to resolve tiers for"
        return 0
    fi

    log_info "Resolving NFS Endurance IOPS tiers via IBM Cloud API..."

    # Login non-interactively
    if ! ibmcloud login --apikey "${IBMCLOUD_API_KEY}" --no-region -q &>/dev/null; then
        log_warn "ibmcloud login failed — skipping NFS IOPS tier resolution"
        return 0
    fi

    # Fetch endurance volume list
    local volumes_json
    volumes_json="$(ibmcloud sl file volume-list -t endurance --output json 2>/dev/null)" || {
        log_warn "Failed to list endurance volumes — skipping NFS IOPS tier resolution"
        return 0
    }

    if [[ -z "${volumes_json}" ]] || [[ "${volumes_json}" == "[]" ]]; then
        log_warn "No endurance volumes returned — skipping NFS IOPS tier resolution"
        return 0
    fi

    : > "${nfs_tiers_file}"
    local resolved=0

    while IFS=: read -r label ds_name _policy _type; do
        [[ -z "${label}" ]] && continue

        # Get NFS server hostname and remote path from govc
        local remote_host remote_path
        remote_host="$(govc datastore.info -json "${ds_name}" 2>/dev/null \
            | jq -r '.datastores[0].info.nas.remoteHost // empty')" || true
        remote_path="$(govc datastore.info -json "${ds_name}" 2>/dev/null \
            | jq -r '.datastores[0].info.nas.remotePath // empty')" || true
        # Normalize: strip trailing slash from remote_path for matching
        remote_path="${remote_path%/}"

        if [[ -z "${remote_host}" ]]; then
            log_warn "  ${label}: could not determine remoteHost — skipping"
            continue
        fi

        log_debug "  ${label}: remoteHost=${remote_host} remotePath=${remote_path}"

        # Find candidate volume IDs by serviceResourceBackendIpAddress from list view
        local candidate_ids
        candidate_ids="$(echo "${volumes_json}" | jq -r --arg host "${remote_host}" '
            .[] | select(
                (.serviceResourceBackendIpAddress // "") == $host or
                (.storagetype.hostname // "") == $host or
                (.ip_addr // "") == $host
            ) | .id
        ' 2>/dev/null)" || true

        # DNS resolution fallback if no candidates found
        if [[ -z "${candidate_ids}" ]]; then
            local resolved_ip=""
            if command -v dig &>/dev/null; then
                resolved_ip="$(dig +short "${remote_host}" 2>/dev/null | head -1)" || true
            elif command -v getent &>/dev/null; then
                resolved_ip="$(getent hosts "${remote_host}" 2>/dev/null | awk '{print $1; exit}')" || true
            fi
            if [[ -n "${resolved_ip}" && "${resolved_ip}" != "${remote_host}" ]]; then
                log_debug "  ${label}: resolved ${remote_host} → ${resolved_ip}"
                candidate_ids="$(echo "${volumes_json}" | jq -r --arg ip "${resolved_ip}" '
                    .[] | select(
                        (.serviceResourceBackendIpAddress // "") == $ip or
                        (.ip_addr // "") == $ip
                    ) | .id
                ' 2>/dev/null)" || true
            fi
        fi

        if [[ -z "${candidate_ids}" ]]; then
            log_warn "  ${label}: no matching volume for ${remote_host}"
            continue
        fi

        # For each candidate, fetch volume detail to get mount path + tier
        local tier=""
        while IFS= read -r vol_id; do
            [[ -z "${vol_id}" ]] && continue
            local vol_detail
            vol_detail="$(ibmcloud sl file volume-detail "${vol_id}" --output json 2>/dev/null)" || continue

            # Match by fileNetworkMountAddress (hostname:/path)
            local mount_addr
            mount_addr="$(echo "${vol_detail}" | jq -r '.fileNetworkMountAddress // empty')" || true
            if [[ -n "${mount_addr}" && -n "${remote_path}" ]]; then
                # mount_addr is like "host:/VOL_NAME/data01", remote_path is "/VOL_NAME/data01"
                local mount_path="${mount_addr#*:}"
                mount_path="${mount_path%/}"
                if [[ "${mount_path}" != "${remote_path}" ]]; then
                    log_debug "  ${label}: vol ${vol_id} path mismatch: ${mount_path} != ${remote_path}"
                    continue
                fi
            fi

            # Map storageTierLevel to IOPS/GB tier
            local tier_level
            tier_level="$(echo "${vol_detail}" | jq -r '.storageTierLevel // empty')" || true
            case "${tier_level}" in
                LOW_INTENSITY_TIER)     tier="0.25" ;;
                READHEAVY_TIER)         tier="2" ;;
                WRITEHEAVY_TIER)        tier="4" ;;
                10_IOPS_PER_GB)         tier="10" ;;
                *)
                    # Fallback: compute from provisionedIops if available
                    local prov_iops capacity
                    prov_iops="$(echo "${vol_detail}" | jq -r '.provisionedIops // empty')" || true
                    capacity="$(echo "${vol_detail}" | jq -r '.capacityGb // 0')" || true
                    if [[ -n "${prov_iops}" && -n "${capacity}" ]] && (( capacity > 0 )); then
                        tier="$(awk -v iops="${prov_iops}" -v cap="${capacity}" 'BEGIN {
                            ratio = iops / cap
                            if (ratio <= 0.5)       print "0.25"
                            else if (ratio <= 3)    print "2"
                            else if (ratio <= 7)    print "4"
                            else                    print "10"
                        }')"
                    else
                        log_debug "  ${label}: vol ${vol_id} unknown tier: ${tier_level}"
                        continue
                    fi
                    ;;
            esac
            log_debug "  ${label}: vol ${vol_id} matched (tier_level=${tier_level})"
            break
        done <<< "${candidate_ids}"

        if [[ -z "${tier}" ]]; then
            log_warn "  ${label}: could not determine IOPS tier for ${remote_host}"
            continue
        fi

        echo "${label}=${tier}" >> "${nfs_tiers_file}"
        resolved=$(( resolved + 1 ))
        log_info "  ${label}: ${tier} IOPS/GB (${remote_host})"
    done <<< "${nfs_targets}"

    # Apply manual overrides from NFS_IOPS_TIERS
    if [[ -n "${NFS_IOPS_TIERS:-}" ]]; then
        log_info "Applying manual NFS IOPS tier overrides..."
        local IFS=';'
        for entry in ${NFS_IOPS_TIERS}; do
            local override_label="${entry%%=*}"
            local override_tier="${entry#*=}"
            if [[ -n "${override_label}" && -n "${override_tier}" ]]; then
                # Remove any existing entry for this label, then add override
                if grep -q "^${override_label}=" "${nfs_tiers_file}" 2>/dev/null; then
                    local tmp_tiers
                    tmp_tiers="$(grep -v "^${override_label}=" "${nfs_tiers_file}")"
                    echo "${tmp_tiers}" > "${nfs_tiers_file}"
                fi
                echo "${override_label}=${override_tier}" >> "${nfs_tiers_file}"
                resolved=$(( resolved + 1 ))
                log_info "  ${override_label}: manual override → ${override_tier} IOPS/GB"
            fi
        done
    fi

    if (( resolved > 0 )); then
        log_info "Resolved IOPS tiers for ${resolved} NFS target(s) → ${nfs_tiers_file}"
    else
        log_warn "Could not resolve IOPS tiers for any NFS targets"
        rm -f "${nfs_tiers_file}"
    fi
}

# Collect environment metadata (vCenter version, host specs, datastore info)
# Writes JSON to ${RESULTS_DIR}/.env-metadata
collect_env_metadata() {
    local metadata_file="${RESULTS_DIR}/.env-metadata"

    if ! command -v python3 &>/dev/null; then
        log_warn "python3 not found — skipping environment metadata collection"
        return 0
    fi

    log_info "Collecting environment metadata..."

    # vCenter info
    local about_json
    about_json="$(govc about -json 2>/dev/null)" || about_json="{}"

    # Cluster name
    local cluster_name="${GOVC_CLUSTER:-}"

    # Host list
    local hosts_list
    hosts_list="$(govc find -type h 2>/dev/null)" || hosts_list=""
    local host_count=0
    local first_host=""
    if [[ -n "${hosts_list}" ]]; then
        host_count="$(echo "${hosts_list}" | wc -l | tr -d ' ')"
        first_host="$(echo "${hosts_list}" | head -1)"
    fi

    # Host info (from first host as representative sample)
    local host_json="{}"
    if [[ -n "${first_host}" ]]; then
        host_json="$(govc host.info -json "${first_host}" 2>/dev/null)" || host_json="{}"
    fi

    # Datastore info
    local ds_json
    ds_json="$(govc datastore.info -json 2>/dev/null)" || ds_json="{}"

    # ESA detection: check if any vSAN policy names contain "ESA"
    local is_esa="false"
    if [[ -f "${STORAGE_TARGETS_FILE}" ]]; then
        if grep -qi 'ESA' "${STORAGE_TARGETS_FILE}" 2>/dev/null; then
            is_esa="true"
        fi
    fi
    # Also check storage policy names
    if [[ "${is_esa}" == "false" ]]; then
        local policy_names
        policy_names="$(govc storage.policy.ls 2>/dev/null)" || policy_names=""
        if echo "${policy_names}" | grep -qi 'ESA'; then
            is_esa="true"
        fi
    fi

    # Resolve VM size config
    local vm_size_label="${DEFAULT_VM_SIZE:-medium}"
    local vm_vcpu="" vm_memory=""
    for sz in "${VM_SIZES[@]}"; do
        local sz_label="${sz%%:*}"
        if [[ "${sz_label}" == "${vm_size_label}" ]]; then
            local sz_rest="${sz#*:}"
            vm_vcpu="${sz_rest%%:*}"
            vm_memory="${sz_rest#*:}"
            break
        fi
    done

    # Write govc JSON outputs to temp files for safe python parsing
    local tmp_about tmp_host tmp_ds
    tmp_about="$(mktemp)"
    tmp_host="$(mktemp)"
    tmp_ds="$(mktemp)"
    echo "${about_json}" > "${tmp_about}"
    echo "${host_json}" > "${tmp_host}"
    echo "${ds_json}" > "${tmp_ds}"

    # Build JSON via python3 for well-formed output
    python3 - "${tmp_about}" "${tmp_host}" "${tmp_ds}" \
        "${cluster_name}" "${host_count}" "${is_esa}" \
        "${vm_size_label}" "${vm_vcpu:-0}" "${vm_memory:-0}" \
        "${FIO_RUNTIME}" "${FIO_IODEPTH}" "${FIO_TEST_FILE_SIZE}" \
        "${metadata_file}" <<'PYEOF'
import json, sys

about_file, host_file, ds_file = sys.argv[1], sys.argv[2], sys.argv[3]
cluster_name, host_count, is_esa_str = sys.argv[4], int(sys.argv[5]), sys.argv[6]
vm_size, vm_vcpu, vm_memory = sys.argv[7], int(sys.argv[8]), int(sys.argv[9])
fio_runtime, fio_iodepth, fio_filesize = sys.argv[10], int(sys.argv[11]), sys.argv[12]
metadata_file = sys.argv[13]

about = json.load(open(about_file))
host_info = json.load(open(host_file))
ds_info = json.load(open(ds_file))

result = {}

# vCenter
vc = about.get('about', about.get('About', {}))
result['vcenter'] = {
    'name': vc.get('name', vc.get('Name', '')),
    'version': vc.get('version', vc.get('Version', '')),
    'build': vc.get('build', vc.get('Build', ''))
}

# Cluster
result['cluster'] = cluster_name
result['host_count'] = host_count

# Host specs (from first host)
hosts = host_info.get('hostSystems', host_info.get('HostSystems', []))
if hosts:
    h = hosts[0]
    hw = h.get('summary', {}).get('hardware', {})
    config = h.get('summary', {}).get('config', {})
    product = config.get('product', {})
    result['host_specs'] = {
        'cpu_model': hw.get('cpuModel', ''),
        'cpu_cores': hw.get('numCpuCores', 0),
        'cpu_threads': hw.get('numCpuThreads', 0),
        'ram_gb': round(hw.get('memorySize', 0) / (1024**3)),
        'vendor': hw.get('vendor', ''),
        'model': hw.get('model', ''),
        'esxi_version': product.get('fullName', product.get('version', ''))
    }
else:
    result['host_specs'] = {}

# Datastores
vsan_ds = []
nfs_ds = []
for ds in ds_info.get('datastores', ds_info.get('Datastores', [])):
    s = ds.get('summary', {})
    name = s.get('name', '')
    ds_type = s.get('type', '')
    cap_gb = round(s.get('capacity', 0) / (1024**3))
    free_gb = round(s.get('freeSpace', 0) / (1024**3))
    entry = {'name': name, 'capacity_gb': cap_gb, 'free_gb': free_gb}
    if ds_type.lower() == 'vsan':
        vsan_ds.append(entry)
    elif ds_type.lower() in ('nfs', 'nfs41'):
        nfs_ds.append(entry)

result['vsan_datastores'] = vsan_ds
result['nfs_datastores'] = nfs_ds
result['is_esa'] = is_esa_str == 'true'

# Test VM config
result['test_vm'] = {
    'size': vm_size,
    'vcpu': vm_vcpu,
    'memory_mb': vm_memory,
    'fio_runtime': fio_runtime,
    'fio_iodepth': fio_iodepth,
    'fio_file_size': fio_filesize
}

with open(metadata_file, 'w') as f:
    json.dump(result, f, indent=2)
print('OK')
PYEOF
    local rc=$?
    rm -f "${tmp_about}" "${tmp_host}" "${tmp_ds}"

    if (( rc == 0 )); then
        log_info "Environment metadata written: ${metadata_file}"
    else
        log_warn "Failed to collect environment metadata"
    fi
}

# ============================================================================
# Main
# ============================================================================

main() {
    log_info "=== Phase 2: Discover Storage Targets ==="

    # Verify govc connectivity
    verify_govc_connection

    # Get host count
    local host_count
    host_count="$(get_host_count)"
    log_info "ESXi hosts in cluster: ${host_count}"

    # Initialize results directory and targets file
    mkdir -p "${RESULTS_DIR}"
    : > "${STORAGE_TARGETS_FILE}"

    # Discover targets
    discover_vsan_targets "${host_count}"
    echo ""
    discover_nfs_targets

    # Resolve NFS IOPS tiers from IBM Cloud API (optional)
    echo ""
    resolve_nfs_tiers

    # Collect environment metadata for reports
    echo ""
    collect_env_metadata

    # Summary
    echo ""
    log_info "=== Storage Targets Summary ==="
    if [[ ! -s "${STORAGE_TARGETS_FILE}" ]]; then
        log_error "No storage targets discovered!"
        log_error "Ensure vSAN and/or NFS datastores are configured."
        return 1
    fi

    local total_targets
    total_targets="$(wc -l < "${STORAGE_TARGETS_FILE}" | tr -d ' ')"
    local vsan_count
    vsan_count="$(grep -c ':vsan$' "${STORAGE_TARGETS_FILE}" || echo 0)"
    local nfs_count
    nfs_count="$(grep -c ':nfs$' "${STORAGE_TARGETS_FILE}" || echo 0)"

    log_info "Total targets: ${total_targets} (vSAN: ${vsan_count}, NFS: ${nfs_count})"
    log_info ""
    log_info "Targets file: ${STORAGE_TARGETS_FILE}"
    log_info "Contents:"
    while IFS=: read -r label ds policy type; do
        log_info "  [${type}] ${label} → datastore: ${ds}, policy: ${policy}"
    done < "${STORAGE_TARGETS_FILE}"

    log_info ""
    log_info "=== Storage discovery complete ==="
}

main "$@"
