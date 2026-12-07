#!/usr/bin/env bash
# 06-generate-report.sh — Generate HTML (Chart.js), Markdown, XLSX, and ranking reports
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/00-config.sh"
source "${LIB_DIR}/vm-helpers.sh"
source "${LIB_DIR}/report-helpers.sh"

# ============================================================================
# CLI Flags
# ============================================================================
COMPARE_TARGETS=""  # --compare: comma-separated targets to compare
RUN_RANK=false      # --rank: include ranking tables

usage() {
    cat <<'EOF'
Usage: 06-generate-report.sh [OPTIONS]

Options:
  --run ID          Use a specific run ID (results/runs/<ID>)
  --compare T1,T2   Compare specific storage targets
  --rank            Include weighted composite ranking tables
  -h, --help        Show this help
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --run)
            export RUN_ID="$2"; shift 2
            RESULTS_DIR="${RESULTS_BASE_DIR}/runs/${RUN_ID}"
            CHECKPOINT_FILE="${RESULTS_DIR}/.checkpoint"
            STORAGE_TARGETS_FILE="${RESULTS_DIR}/storage-targets.txt"
            ;;
        --compare) COMPARE_TARGETS="$2"; shift 2 ;;
        --rank)    RUN_RANK=true; shift ;;
        -h|--help) usage; exit 0 ;;
        *)         log_error "Unknown option: $1"; usage; exit 1 ;;
    esac
done

# ============================================================================
# HTML Report Generation
# ============================================================================

generate_html_report() {
    local csv_file="${RESULTS_DIR}/results.csv"
    local html_file="${RESULTS_DIR}/report.html"

    if [[ ! -f "${csv_file}" ]]; then
        log_error "CSV file not found: ${csv_file}"
        return 1
    fi

    log_info "Generating interactive HTML report..."
    generate_main_html_report "${csv_file}" "${html_file}"
}

# ============================================================================
# Ranking HTML
# ============================================================================

generate_ranking_report() {
    local csv_file="${RESULTS_DIR}/results.csv"
    local ranking_html="${RESULTS_DIR}/ranking.html"

    if [[ ! -f "${csv_file}" ]]; then
        log_error "CSV file not found: ${csv_file}"
        return 1
    fi

    log_info "Computing composite rankings..."

    local rank_file
    rank_file="$(mktemp)"
    compute_composite_ranking "${csv_file}" "${rank_file}"

    local has_data
    has_data="$(tail -n +2 "${rank_file}" | wc -l | tr -d ' ')"
    if (( has_data == 0 )); then
        log_warn "No ranking data available. Requires: random-rw.fio/4k, sequential-rw.fio/1m, mixed-70-30.fio/4k"
        rm -f "${rank_file}"
        return 1
    fi

    log_info "Generating ranking HTML report..."
    generate_ranking_html_report "${csv_file}" "${rank_file}" "${ranking_html}"

    rm -f "${rank_file}"
}

# ============================================================================
# Markdown Report
# ============================================================================

generate_markdown_report() {
    local csv_file="${RESULTS_DIR}/results.csv"
    local md_file="${RESULTS_DIR}/report.md"

    if [[ ! -f "${csv_file}" ]]; then
        log_error "CSV file not found: ${csv_file}"
        return 1
    fi

    log_info "Generating Markdown report..."

    {
        echo '# Compare vSAN and NFS storage performance on VCF'
        echo ''
        echo 'Fio results for each vSAN policy and NFS Endurance tier in this run: test setup, IOPS and throughput per workload, and a weighted ranking of the targets.'
        echo ''
        echo '## Terms used in this report'
        echo ''
        echo '- **Storage target**: one vSAN storage policy or one NFS Endurance datastore that a test VM writes to.'
        echo '- **IOPS**: input/output operations per second.'
        echo '- **Latency**: the time one operation takes, in milliseconds. A lower value is faster.'
        echo '- **p99 latency**: the latency that 99 percent of operations beat.'
        echo '- **Composite score**: a weighted combination of the per-workload results, used for the ranking.'
        echo ""

        # --- Test Configuration ---
        echo "## Test Configuration"
        echo ""
        local total_results
        total_results="$(tail -n +2 "${csv_file}" | wc -l | tr -d ' ')"
        local targets
        targets="$(tail -n +2 "${csv_file}" | cut -d',' -f2 | sort -u)"
        local target_count
        target_count="$(echo "${targets}" | wc -l | tr -d ' ')"
        local profiles
        profiles="$(tail -n +2 "${csv_file}" | cut -d',' -f6 | sort -u | tr '\n' ', ' | sed 's/,$//')"
        local block_sizes
        block_sizes="$(tail -n +2 "${csv_file}" | cut -d',' -f7 | sort -u | tr '\n' ', ' | sed 's/,$//')"
        local disk_sizes
        disk_sizes="$(tail -n +2 "${csv_file}" | cut -d',' -f8 | sort -un | tr '\n' ', ' | sed 's/,$//')"
        local conc_levels
        conc_levels="$(tail -n +2 "${csv_file}" | cut -d',' -f9 | sort -un | tr '\n' ', ' | sed 's/,$//')"

        echo "| Parameter | Value |"
        echo "| --- | --- |"
        echo "| Total Results | ${total_results} |"
        echo "| Storage Targets | ${target_count} |"
        echo "| FIO Profiles | ${profiles} |"
        echo "| Block Sizes | ${block_sizes} |"
        echo "| Disk Sizes (GB) | ${disk_sizes} |"
        echo "| Concurrency Levels | ${conc_levels} |"
        echo ""

        # --- Test Environment ---
        local env_metadata_file="${RESULTS_DIR}/.env-metadata"
        if [[ -f "${env_metadata_file}" ]]; then
            echo "## Test Environment"
            echo ""

            local vc_name vc_version vc_build cluster hcount
            vc_name="$(jq -r '.vcenter.name // ""' "${env_metadata_file}")"
            vc_version="$(jq -r '.vcenter.version // ""' "${env_metadata_file}")"
            vc_build="$(jq -r '.vcenter.build // ""' "${env_metadata_file}")"
            cluster="$(jq -r '.cluster // ""' "${env_metadata_file}")"
            hcount="$(jq -r '.host_count // 0' "${env_metadata_file}")"

            local cpu_model cpu_cores cpu_threads ram_gb vendor hmodel esxi_ver is_esa
            cpu_model="$(jq -r '.host_specs.cpu_model // ""' "${env_metadata_file}")"
            cpu_cores="$(jq -r '.host_specs.cpu_cores // 0' "${env_metadata_file}")"
            cpu_threads="$(jq -r '.host_specs.cpu_threads // 0' "${env_metadata_file}")"
            ram_gb="$(jq -r '.host_specs.ram_gb // 0' "${env_metadata_file}")"
            vendor="$(jq -r '.host_specs.vendor // ""' "${env_metadata_file}")"
            hmodel="$(jq -r '.host_specs.model // ""' "${env_metadata_file}")"
            esxi_ver="$(jq -r '.host_specs.esxi_version // ""' "${env_metadata_file}")"
            is_esa="$(jq -r '.is_esa // false' "${env_metadata_file}")"

            local vm_size vm_vcpu vm_mem fio_rt fio_iod fio_fs
            vm_size="$(jq -r '.test_vm.size // ""' "${env_metadata_file}")"
            vm_vcpu="$(jq -r '.test_vm.vcpu // 0' "${env_metadata_file}")"
            vm_mem="$(jq -r '.test_vm.memory_mb // 0' "${env_metadata_file}")"
            fio_rt="$(jq -r '.test_vm.fio_runtime // ""' "${env_metadata_file}")"
            fio_iod="$(jq -r '.test_vm.fio_iodepth // 0' "${env_metadata_file}")"
            fio_fs="$(jq -r '.test_vm.fio_file_size // ""' "${env_metadata_file}")"

            echo "| Property | Value |"
            echo "| --- | --- |"
            echo "| vCenter | ${vc_name} ${vc_version} (build ${vc_build}) |"
            echo "| Cluster | ${cluster} |"
            echo "| Hosts | ${hcount} |"
            echo "| ESXi | ${esxi_ver} |"
            echo "| Server | ${vendor} ${hmodel} |"
            echo "| CPU | ${cpu_model} (${cpu_cores}C/${cpu_threads}T) |"
            echo "| RAM | ${ram_gb} GB |"
            echo "| vSAN ESA | ${is_esa} |"

            # Datastore summary
            local vsan_ds_summary nfs_ds_summary
            vsan_ds_summary="$(jq -r '[.vsan_datastores[] | .name + " (" + (.capacity_gb|tostring) + " GB)"] | join(", ") // "N/A"' "${env_metadata_file}" 2>/dev/null)"
            nfs_ds_summary="$(jq -r '[.nfs_datastores[] | .name + " (" + (.capacity_gb|tostring) + " GB)"] | join(", ") // "N/A"' "${env_metadata_file}" 2>/dev/null)"
            echo "| vSAN Datastores | ${vsan_ds_summary:-N/A} |"
            echo "| NFS Datastores | ${nfs_ds_summary:-N/A} |"
            echo "| Test VM | ${vm_size} (${vm_vcpu} vCPU, ${vm_mem} MB) |"
            echo "| fio Runtime | ${fio_rt} |"
            echo "| fio IO Depth | ${fio_iod} |"
            echo "| fio File Size | ${fio_fs} |"
            echo ""
        fi

        # --- Storage Targets ---
        echo "## Storage Targets"
        echo ""
        echo "| Target | Type | Description |"
        echo "| --- | --- | --- |"
        while IFS= read -r target; do
            [[ -z "${target}" ]] && continue
            local stype
            stype="$(tail -n +2 "${csv_file}" | awk -F',' -v t="${target}" '$2==t {print $3; exit}')"
            local info
            info="$(classify_target_info "${stype}" "${target}")"
            local info_type info_desc
            info_type="$(echo "${info}" | cut -f1)"
            info_desc="$(echo "${info}" | cut -f2)"
            echo "| ${target} | ${info_type} | ${info_desc} |"
        done <<< "${targets}"
        echo ""

        # --- Random 4K Results ---
        local has_random
        has_random="$(tail -n +2 "${csv_file}" | awk -F',' '$6=="random-rw.fio" && $7=="4k"' | wc -l | tr -d ' ')"
        if (( has_random > 0 )); then
            echo "## Random 4K I/O Performance"
            echo ""
            echo "| Target | Disk GB | Jobs | Read IOPS | Write IOPS | Read Lat (ms) | Write Lat (ms) |"
            echo "| --- | --- | --- | --- | --- | --- | --- |"
            tail -n +2 "${csv_file}" | awk -F',' '$6=="random-rw.fio" && $7=="4k" {
                printf "| %s | %s | %s | %s | %s | %.2f | %.2f |\n", $2, $8, $9, $11, $15, $19/1000, $20/1000
            }' | sort
            echo ""
        fi

        # --- Sequential 1M Results ---
        local has_seq
        has_seq="$(tail -n +2 "${csv_file}" | awk -F',' '$6=="sequential-rw.fio" && $7=="1m"' | wc -l | tr -d ' ')"
        if (( has_seq > 0 )); then
            echo "## Sequential 1M Throughput"
            echo ""
            echo "| Target | Disk GB | Jobs | Read MiB/s | Write MiB/s | Read Lat (ms) | Write Lat (ms) |"
            echo "| --- | --- | --- | --- | --- | --- | --- |"
            tail -n +2 "${csv_file}" | awk -F',' '$6=="sequential-rw.fio" && $7=="1m" {
                printf "| %s | %s | %s | %.1f | %.1f | %.2f | %.2f |\n", $2, $8, $9, $12/1024, $16/1024, $19/1000, $20/1000
            }' | sort
            echo ""
        fi

        # --- All Results by Target ---
        echo "## All Results by Storage Target"
        echo ""

        while IFS= read -r target; do
            [[ -z "${target}" ]] && continue
            local stype
            stype="$(tail -n +2 "${csv_file}" | awk -F',' -v t="${target}" '$2==t {print $3; exit}')"
            local classification
            classification="$(classify_target "${stype}" "${target}")"

            echo "### ${classification} (${target})"
            echo ""

            local sub_csv
            sub_csv="$(mktemp)"
            echo "Profile,Block Size,Disk GB,Jobs,Read IOPS,Write IOPS,Read BW KB/s,Write BW KB/s,Read Lat us,Write Lat us" > "${sub_csv}"
            tail -n +2 "${csv_file}" | awk -F',' -v t="${target}" '$2==t {printf "%s,%s,%s,%s,%s,%s,%s,%s,%s,%s\n",$6,$7,$8,$9,$11,$15,$12,$16,$19,$20}' >> "${sub_csv}"

            csv_to_markdown_table "${sub_csv}"
            echo ""

            rm -f "${sub_csv}"
        done <<< "${targets}"

        # --- Rankings ---
        if ${RUN_RANK}; then
            local rank_file
            rank_file="$(mktemp)"
            compute_composite_ranking "${csv_file}" "${rank_file}"

            local has_data
            has_data="$(tail -n +2 "${rank_file}" | wc -l | tr -d ' ')"
            if (( has_data == 0 )); then
                echo "## Performance Rankings"
                echo ""
                echo "No ranking data available. Requires: random-rw.fio/4k, sequential-rw.fio/1m, mixed-70-30.fio/4k"
                echo ""
            else
                echo "## Performance Rankings"
                echo ""
                echo "Weighted composite score — best performer = 100. Weights: Random IOPS 40%, Sequential BW 30%, Mixed IOPS 20%, p99 Latency 10%."
                echo ""

                echo "### Overall Composite Score"
                echo ""
                echo "| Rank | Target | Type | Random IOPS (40%) | Seq BW (30%) | Mixed IOPS (20%) | p99 Lat (10%) | Composite |"
                echo "| --- | --- | --- | --- | --- | --- | --- | --- |"

                local rank=0
                tail -n +2 "${rank_file}" | while IFS=',' read -r target stype rand_iops seq_bw mixed_iops p99_lat rs bs2 ms ls composite; do
                    rank=$(( rank + 1 ))
                    local classification
                    classification="$(classify_target "${stype}" "${target}")"
                    echo "| ${rank} | ${target} | ${classification} | ${rs} | ${bs2} | ${ms} | ${ls} | **${composite}** |"
                done
                echo ""

                echo "### Per-Workload Breakdown"
                echo ""
                echo "#### Random 4K IOPS"
                echo ""
                echo "| Rank | Target | Type | Total IOPS | Score |"
                echo "| --- | --- | --- | --- | --- |"
                rank=0
                tail -n +2 "${rank_file}" | sort -t',' -k3 -rn | while IFS=',' read -r target stype rand_iops seq_bw mixed_iops p99_lat rs bs2 ms ls composite; do
                    rank=$(( rank + 1 ))
                    local classification
                    classification="$(classify_target "${stype}" "${target}")"
                    echo "| ${rank} | ${target} | ${classification} | ${rand_iops} | ${rs} |"
                done
                echo ""

                echo "#### Sequential 1M Throughput"
                echo ""
                echo "| Rank | Target | Type | Total MiB/s | Score |"
                echo "| --- | --- | --- | --- | --- |"
                rank=0
                tail -n +2 "${rank_file}" | sort -t',' -k4 -rn | while IFS=',' read -r target stype rand_iops seq_bw mixed_iops p99_lat rs bs2 ms ls composite; do
                    rank=$(( rank + 1 ))
                    local classification
                    classification="$(classify_target "${stype}" "${target}")"
                    echo "| ${rank} | ${target} | ${classification} | ${seq_bw} | ${bs2} |"
                done
                echo ""

                echo "#### Mixed 70/30 4K IOPS"
                echo ""
                echo "| Rank | Target | Type | Total IOPS | Score |"
                echo "| --- | --- | --- | --- | --- |"
                rank=0
                tail -n +2 "${rank_file}" | sort -t',' -k5 -rn | while IFS=',' read -r target stype rand_iops seq_bw mixed_iops p99_lat rs bs2 ms ls composite; do
                    rank=$(( rank + 1 ))
                    local classification
                    classification="$(classify_target "${stype}" "${target}")"
                    echo "| ${rank} | ${target} | ${classification} | ${mixed_iops} | ${ms} |"
                done
                echo ""

                echo "#### p99 Latency — Random 4K (lower is better)"
                echo ""
                echo "| Rank | Target | Type | Avg p99 (ns) | Score |"
                echo "| --- | --- | --- | --- | --- |"
                rank=0
                tail -n +2 "${rank_file}" | sort -t',' -k6 -n | while IFS=',' read -r target stype rand_iops seq_bw mixed_iops p99_lat rs bs2 ms ls composite; do
                    rank=$(( rank + 1 ))
                    local classification
                    classification="$(classify_target "${stype}" "${target}")"
                    echo "| ${rank} | ${target} | ${classification} | ${p99_lat} | ${ls} |"
                done
                echo ""
            fi

            rm -f "${rank_file}"
        fi

    } > "${md_file}"

    log_info "Markdown report generated: ${md_file}"
}

# ============================================================================
# XLSX Report
# ============================================================================

generate_xlsx_report() {
    local csv_file="${RESULTS_DIR}/results.csv"
    local xlsx_file="${RESULTS_DIR}/report.xlsx"

    csv_to_xlsx "${csv_file}" "${xlsx_file}"
}

# ============================================================================
# Main
# ============================================================================

# ============================================================================
# Scale-Test Reports (one per pool in scale-test/)
# ============================================================================

generate_all_scale_test_reports() {
    local scale_root="${RESULTS_DIR}/scale-test"
    [[ -d "${scale_root}" ]] || return 0

    local generated=0
    for pool_dir in "${scale_root}"/*/; do
        [[ -d "${pool_dir}" ]] || continue
        local pool_name
        pool_name="$(basename "${pool_dir}")"
        local ramp_csv="${pool_dir}ramp.csv"
        local ramp_summary="${pool_dir}ramp-summary.json"

        if [[ ! -f "${ramp_csv}" || ! -f "${ramp_summary}" ]]; then
            log_warn "Skipping ${pool_name}: missing ramp.csv or ramp-summary.json"
            continue
        fi

        local html_file="${pool_dir}scale-test-report.html"
        log_info "Generating scale-test report for ${pool_name}..."
        if generate_scale_test_html_report "${ramp_csv}" "${ramp_summary}" "${html_file}"; then
            generated=$(( generated + 1 ))
        fi
    done

    if (( generated > 0 )); then
        log_info "Generated ${generated} scale-test report(s)"
    fi
}

main() {
    log_info "=== Phase 5: Generate Reports ==="

    # Scale-test runs have no results.csv — short-circuit to scale-test reports.
    if [[ -d "${RESULTS_DIR}/scale-test" ]] && [[ ! -s "${RESULTS_DIR}/results.csv" ]]; then
        log_info "Scale-test run detected — generating per-pool scale-test reports..."
        generate_all_scale_test_reports

        echo ""
        log_info "============================================"
        log_info "Report Generation Complete (scale-test)"
        log_info "============================================"
        for pool_dir in "${RESULTS_DIR}/scale-test"/*/; do
            [[ -d "${pool_dir}" ]] || continue
            local pool_name
            pool_name="$(basename "${pool_dir}")"
            if [[ -f "${pool_dir}scale-test-report.html" ]]; then
                log_info "  HTML:    ${pool_dir}scale-test-report.html"
            fi
            log_info "  CSV:     ${pool_dir}ramp.csv"
            log_info "  Summary: ${pool_dir}ramp-summary.json"
        done
        log_info "============================================"
        return 0
    fi

    local csv_file="${RESULTS_DIR}/results.csv"
    if [[ ! -f "${csv_file}" ]]; then
        log_error "CSV file not found: ${csv_file}"
        log_error "Run 05-collect-results.sh first."
        return 1
    fi

    local result_count
    result_count="$(tail -n +2 "${csv_file}" | wc -l | tr -d ' ')"
    if (( result_count == 0 )); then
        log_error "CSV file has no data rows"
        return 1
    fi

    log_info "Generating reports from ${result_count} results..."

    # Generate all report formats
    generate_html_report
    generate_markdown_report
    generate_xlsx_report || true  # XLSX is optional

    # Generate ranking report if requested
    if ${RUN_RANK}; then
        generate_ranking_report || true
    fi

    # Generate scale-test reports if any are present (mixed-mode run)
    generate_all_scale_test_reports

    echo ""
    log_info "============================================"
    log_info "Report Generation Complete"
    log_info "============================================"
    log_info "  HTML:     ${RESULTS_DIR}/report.html"
    if [[ -f "${RESULTS_DIR}/ranking.html" ]]; then
        log_info "  Ranking:  ${RESULTS_DIR}/ranking.html"
    fi
    log_info "  Markdown: ${RESULTS_DIR}/report.md"
    if [[ -f "${RESULTS_DIR}/report.xlsx" ]]; then
        log_info "  XLSX:     ${RESULTS_DIR}/report.xlsx"
    fi
    log_info "  CSV:      ${csv_file}"
    log_info "============================================"
}

main "$@"
