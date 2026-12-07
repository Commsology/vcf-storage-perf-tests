#!/usr/bin/env bash
# 05-collect-results.sh — Aggregate fio JSON results into a single CSV
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/00-config.sh"
source "${LIB_DIR}/vm-helpers.sh"
source "${LIB_DIR}/report-helpers.sh"

# ============================================================================
# CLI Flags
# ============================================================================
while [[ $# -gt 0 ]]; do
    case "$1" in
        --run)
            export RUN_ID="$2"; shift 2
            RESULTS_DIR="${RESULTS_BASE_DIR}/runs/${RUN_ID}"
            CHECKPOINT_FILE="${RESULTS_DIR}/.checkpoint"
            STORAGE_TARGETS_FILE="${RESULTS_DIR}/storage-targets.txt"
            ;;
        -h|--help)
            echo "Usage: 05-collect-results.sh [--run ID]"
            exit 0
            ;;
        *)  log_error "Unknown option: $1"; exit 1 ;;
    esac
done

# ============================================================================
# Main
# ============================================================================

main() {
    log_info "=== Phase 4: Collect Results ==="

    if [[ ! -d "${RESULTS_DIR}" ]]; then
        log_error "Results directory not found: ${RESULTS_DIR}"
        return 1
    fi

    # Scale-test runs produce per-VM fio JSON under scale-test/<pool>/step-*/vm-*/
    # but those files have no test-metadata.json sibling — the ramp.csv produced
    # by scale_test_pool() is authoritative. If the only results in this run are
    # from --scale-test, skip standard aggregation entirely so reporting picks
    # up the scale-test output cleanly.
    local has_standard_results=false
    if find "${RESULTS_DIR}" -name "test-metadata.json" -type f 2>/dev/null \
            | grep -qv "/scale-test/"; then
        has_standard_results=true
    fi
    if [[ -d "${RESULTS_DIR}/scale-test" ]] && ! ${has_standard_results}; then
        log_info "Scale-test run detected — skipping standard CSV aggregation."
        log_info "Per-pool ramp.csv files are in ${RESULTS_DIR}/scale-test/<pool>/"
        return 0
    fi

    local csv_file="${RESULTS_DIR}/results.csv"
    local total=0
    local valid=0
    local invalid=0

    # Write CSV header
    echo "${CSV_HEADER}" > "${csv_file}"

    # Find all fio output JSON files (excluding scale-test outputs)
    log_info "Scanning for fio results in ${RESULTS_DIR}..."

    while IFS= read -r json_file; do
        total=$(( total + 1 ))

        local dir
        dir="$(dirname "${json_file}")"
        local metadata_file="${dir}/test-metadata.json"

        if [[ ! -f "${metadata_file}" ]]; then
            log_warn "Missing metadata for: ${json_file}"
            invalid=$(( invalid + 1 ))
            continue
        fi

        # Validate fio JSON
        if ! jq empty "${json_file}" 2>/dev/null; then
            log_warn "Invalid JSON: ${json_file}"
            invalid=$(( invalid + 1 ))
            continue
        fi

        # Check for actual job data
        local job_count
        job_count="$(jq '.jobs | length' "${json_file}" 2>/dev/null)" || job_count=0
        if (( job_count == 0 )); then
            log_warn "No fio jobs in: ${json_file}"
            invalid=$(( invalid + 1 ))
            continue
        fi

        # Convert to CSV row
        local row
        row="$(fio_json_to_csv_row "${json_file}" "${metadata_file}")" || {
            log_warn "Failed to convert: ${json_file}"
            invalid=$(( invalid + 1 ))
            continue
        }

        echo "${row}" >> "${csv_file}"
        valid=$(( valid + 1 ))

    done < <(find "${RESULTS_DIR}" -name "fio-output.json" -type f -not -path "*/scale-test/*" 2>/dev/null | sort)

    # Summary
    echo ""
    log_info "============================================"
    log_info "Results Collection Summary"
    log_info "============================================"
    log_info "  Total files found: ${total}"
    log_info "  Valid results:     ${valid}"
    log_info "  Invalid/skipped:   ${invalid}"
    log_info "  CSV output:        ${csv_file}"

    if (( valid > 0 )); then
        local csv_lines
        csv_lines="$(wc -l < "${csv_file}" | tr -d ' ')"
        log_info "  CSV rows:          $(( csv_lines - 1 )) (plus header)"
    fi
    log_info "============================================"

    if (( valid == 0 )); then
        log_error "No valid results found!"
        return 1
    fi

    # Print quick summary of storage targets in results
    log_info ""
    log_info "Results by storage target:"
    tail -n +2 "${csv_file}" | cut -d',' -f2 | sort | uniq -c | while read -r count target; do
        log_info "  ${target}: ${count} results"
    done

    log_info ""
    log_info "=== Results collection complete ==="
}

main "$@"
