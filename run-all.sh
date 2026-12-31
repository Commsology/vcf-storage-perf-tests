#!/usr/bin/env bash
# run-all.sh — End-to-end pipeline wrapper for VCF storage performance tests
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Generate RUN_ID before sourcing config so RESULTS_DIR is routed correctly
export RUN_ID="${RUN_ID:-$(date +%Y%m%d-%H%M%S)}"

source "${SCRIPT_DIR}/00-config.sh"
source "${LIB_DIR}/vm-helpers.sh"
source "${LIB_DIR}/nsx-helpers.sh"

# ============================================================================
# CLI Flags
# ============================================================================
SKIP_NSX=false          # --skip-nsx: skip NSX network setup
SKIP_SETUP=false        # --skip-setup: skip template import
SKIP_DISCOVERY=false    # --skip-discovery: skip storage discovery
DO_CLEANUP=false        # --cleanup: clean up test VMs after run
CLEANUP_ALL=false       # --cleanup-all: clean up everything (VMs + template + NSX)
NO_REPORTS=false        # --no-reports: skip report generation
NOTIFY=false            # --notify: send webhook notification on completion
PASSTHROUGH_ARGS=()     # Arguments passed through to 04-run-tests.sh

usage() {
    cat <<'EOF'
Usage: run-all.sh [OPTIONS] [-- TEST_OPTIONS]

Pipeline Options:
  --run ID            Use a specific run ID (default: auto-generated timestamp)
  --list-runs         List available runs and exit
  --skip-nsx          Skip NSX network setup (01-setup-nsx.sh)
  --skip-setup        Skip template import (02-setup-template.sh)
  --skip-discovery    Skip storage discovery (03-discover-storage.sh)
  --cleanup           Clean up test VMs after pipeline completes
  --cleanup-all       Clean up everything (VMs + template + NSX) after pipeline
  --no-reports        Skip report generation
  --notify            Send webhook notification on completion
  -h, --help          Show this help

Test Options (passed through to 04-run-tests.sh):
  --quick             Quick mode
  --overview          Overview mode
  --rank              Rank mode: targeted workloads + weighted composite scoring
  --scale-test        Capacity test: ramp VM count until p99 SLA breaches (requires --pool)
  --rate-iops N       Per-VM IOPS cap for --scale-test
  --latency-sla MS    Write-p99 SLA in ms for --scale-test
  --parallel N        Parallel VM count
  --pool PATTERN      Storage target filter
  --filter PATTERN    Profile filter
  --exclude PATTERN   Exclude pattern
  --resume            Resume from checkpoint
  --dry-run           Preview the test matrix; skips NSX setup and template import

Examples:
  ./run-all.sh --quick                          # Quick smoke test
  ./run-all.sh --cleanup -- --overview          # Overview with cleanup
  ./run-all.sh --skip-setup -- --pool vsan      # Skip setup, test vSAN only
  ./run-all.sh -- --quick --pool raid1-ftt1     # Quick test on one target
EOF
}

# Parse pipeline args (before --)
while [[ $# -gt 0 ]]; do
    case "$1" in
        --run)
            export RUN_ID="$2"; shift 2
            # Re-derive RESULTS_DIR with the new RUN_ID
            RESULTS_DIR="${RESULTS_BASE_DIR}/runs/${RUN_ID}"
            CHECKPOINT_FILE="${RESULTS_DIR}/.checkpoint"
            STORAGE_TARGETS_FILE="${RESULTS_DIR}/storage-targets.txt"
            ;;
        --list-runs)
            echo "Available runs:"
            if [[ -d "${RESULTS_BASE_DIR}/runs" ]]; then
                _latest_target=""
                if [[ -L "${RESULTS_BASE_DIR}/latest" ]]; then
                    _latest_target="$(readlink "${RESULTS_BASE_DIR}/latest" | sed 's|^runs/||')"
                fi
                for _run_dir in "${RESULTS_BASE_DIR}/runs"/*/; do
                    [[ -d "${_run_dir}" ]] || continue
                    _run_name="$(basename "${_run_dir}")"
                    _marker=""
                    [[ "${_run_name}" == "${_latest_target}" ]] && _marker=" (latest)"
                    _csv_rows=""
                    if [[ -f "${_run_dir}/results.csv" ]]; then
                        _csv_rows=" — $(( $(wc -l < "${_run_dir}/results.csv" | tr -d ' ') - 1 )) results"
                    fi
                    echo "  ${_run_name}${_marker}${_csv_rows}"
                done
            else
                echo "  (none)"
            fi
            exit 0
            ;;
        --skip-nsx)       SKIP_NSX=true; shift ;;
        --skip-setup)     SKIP_SETUP=true; shift ;;
        --skip-discovery) SKIP_DISCOVERY=true; shift ;;
        --cleanup)        DO_CLEANUP=true; shift ;;
        --cleanup-all)    CLEANUP_ALL=true; DO_CLEANUP=true; shift ;;
        --no-reports)     NO_REPORTS=true; shift ;;
        --notify)         NOTIFY=true; shift ;;
        -h|--help)        usage; exit 0 ;;
        --)               shift; PASSTHROUGH_ARGS=("$@"); break ;;
        # Also accept test options directly (without --)
        --quick|--overview|--rank|--scale-test|--resume|--dry-run)
            PASSTHROUGH_ARGS+=("$1"); shift ;;
        --parallel|--pool|--filter|--exclude|--rate-iops|--latency-sla)
            PASSTHROUGH_ARGS+=("$1" "$2"); shift 2 ;;
        *)
            log_error "Unknown option: $1"; usage; exit 1 ;;
    esac
done

# ============================================================================
# Notification
# ============================================================================

send_notification() {
    local status="$1"
    local message="$2"

    if ! ${NOTIFY} || [[ -z "${NOTIFY_WEBHOOK_URL}" ]]; then
        return 0
    fi

    local payload
    payload="$(jq -n \
        --arg status "${status}" \
        --arg message "${message}" \
        --arg timestamp "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" \
        '{text: ("VCF Storage Perf Tests [" + $status + "]: " + $message + " (" + $timestamp + ")")}'
    )"

    curl -s -X POST -H "Content-Type: application/json" -d "${payload}" "${NOTIFY_WEBHOOK_URL}" &>/dev/null || true
}

# ============================================================================
# Pipeline Steps
# ============================================================================

run_step() {
    local step_num="$1"
    local step_name="$2"
    local script="$3"
    shift 3
    local args=("$@")

    echo ""
    log_info "================================================================"
    log_info "Step ${step_num}: ${step_name}"
    log_info "================================================================"
    echo ""

    local start_time
    start_time="$(date +%s)"

    if "${script}" "${args[@]}"; then
        local elapsed=$(( $(date +%s) - start_time ))
        log_info "Step ${step_num} completed in $(_format_duration ${elapsed})"
        return 0
    else
        local elapsed=$(( $(date +%s) - start_time ))
        log_error "Step ${step_num} failed after $(_format_duration ${elapsed})"
        return 1
    fi
}

# ============================================================================
# Main Pipeline
# ============================================================================

main() {
    local pipeline_start
    pipeline_start="$(date +%s)"

    log_info "================================================================"
    log_info "VCF Storage Performance Test Pipeline"
    log_info "================================================================"
    log_info "Started: $(date -u '+%Y-%m-%d %H:%M:%S UTC')"
    log_info "Run ID:  ${RUN_ID}"
    log_info ""

    # Create run directory and update latest symlink
    mkdir -p "${RESULTS_DIR}"
    ln -sfn "runs/${RUN_ID}" "${RESULTS_BASE_DIR}/latest"

    print_config_summary

    # Verify govc connectivity
    verify_govc_connection || {
        log_error "Cannot connect to vCenter. Check GOVC_* environment variables."
        exit 1
    }

    local step=0

    local is_dry_run=false
    for arg in "${PASSTHROUGH_ARGS[@]}"; do
        [[ "${arg}" == "--dry-run" ]] && is_dry_run=true
    done

    # NSX setup and template import create objects, so a dry run skips them.
    # Storage discovery only reads from vCenter and the preview needs its output.
    if ${is_dry_run}; then
        SKIP_NSX=true
        SKIP_SETUP=true
    fi

    # Step 1: NSX Network Setup
    if ! ${SKIP_NSX}; then
        step=$(( step + 1 ))
        run_step "${step}" "NSX Network Setup" "${SCRIPT_DIR}/01-setup-nsx.sh" || {
            send_notification "FAILED" "NSX network setup failed"
            exit 1
        }
        # Re-source config to pick up GOVC_NETWORK from .nsx-state
        source "${SCRIPT_DIR}/00-config.sh"
    else
        log_info "Skipping NSX setup"
    fi

    # Step 2: Setup Template
    if ! ${SKIP_SETUP}; then
        step=$(( step + 1 ))
        run_step "${step}" "Setup VM Template" "${SCRIPT_DIR}/02-setup-template.sh" || {
            send_notification "FAILED" "Template setup failed"
            exit 1
        }
    else
        log_info "Skipping template setup"
    fi

    # Step 3: Discover Storage
    if ! ${SKIP_DISCOVERY}; then
        step=$(( step + 1 ))
        run_step "${step}" "Discover Storage Targets" "${SCRIPT_DIR}/03-discover-storage.sh" || {
            send_notification "FAILED" "Storage discovery failed"
            exit 1
        }
    else
        log_info "Skipping storage discovery (--skip-discovery)"
    fi

    # Step 4: Run Tests
    step=$(( step + 1 ))
    local test_rc=0
    run_step "${step}" "Run Performance Tests" "${SCRIPT_DIR}/04-run-tests.sh" "${PASSTHROUGH_ARGS[@]}" || test_rc=$?

    if (( test_rc != 0 )); then
        log_warn "Some tests failed (exit code: ${test_rc})"
        # Continue to collection/reporting even if some tests failed
    fi

    if ${is_dry_run}; then
        log_info "Dry run complete — skipping collection, reporting, and cleanup"
        exit 0
    fi

    # Step 5: Collect Results
    if ! ${NO_REPORTS}; then
        step=$(( step + 1 ))
        run_step "${step}" "Collect Results" "${SCRIPT_DIR}/05-collect-results.sh" || {
            log_warn "Result collection had issues"
        }

        # Step 6: Generate Reports
        step=$(( step + 1 ))
        local report_args=()
        # Pass --rank if it was in passthrough args
        for arg in "${PASSTHROUGH_ARGS[@]}"; do
            [[ "${arg}" == "--rank" ]] && report_args+=("--rank")
        done
        # 06-generate-report.sh auto-detects scale-test runs via results dir
        run_step "${step}" "Generate Reports" "${SCRIPT_DIR}/06-generate-report.sh" "${report_args[@]}" || {
            log_warn "Report generation had issues"
        }
    else
        log_info "Skipping reports (--no-reports)"
    fi

    # Step 7: Cleanup (optional)
    if ${DO_CLEANUP}; then
        step=$(( step + 1 ))
        local cleanup_args=()
        if ${CLEANUP_ALL}; then
            cleanup_args+=("--all" "--template" "--nsx")
        fi
        run_step "${step}" "Cleanup" "${SCRIPT_DIR}/07-cleanup.sh" "${cleanup_args[@]}" || {
            log_warn "Cleanup had issues"
        }
    fi

    # Final Summary
    local pipeline_elapsed=$(( $(date +%s) - pipeline_start ))
    echo ""
    log_info "================================================================"
    log_info "Pipeline Complete"
    log_info "================================================================"
    log_info "  Duration:  $(_format_duration ${pipeline_elapsed})"
    log_info "  Results:   ${RESULTS_DIR}"

    if [[ -f "${RESULTS_DIR}/report.html" ]]; then
        log_info "  HTML:      ${RESULTS_DIR}/report.html"
    fi
    if [[ -f "${RESULTS_DIR}/ranking.html" ]]; then
        log_info "  Ranking:   ${RESULTS_DIR}/ranking.html"
    fi
    if [[ -f "${RESULTS_DIR}/report.md" ]]; then
        log_info "  Markdown:  ${RESULTS_DIR}/report.md"
    fi
    if [[ -f "${RESULTS_DIR}/results.csv" ]]; then
        log_info "  CSV:       ${RESULTS_DIR}/results.csv"
    fi
    if [[ -d "${RESULTS_DIR}/scale-test" ]]; then
        for _scale_html in "${RESULTS_DIR}/scale-test"/*/scale-test-report.html; do
            [[ -f "${_scale_html}" ]] && log_info "  ScaleTest: ${_scale_html}"
        done
        unset _scale_html
    fi

    log_info "================================================================"

    if (( test_rc != 0 )); then
        send_notification "COMPLETED_WITH_ERRORS" "Pipeline completed with some test failures in $(_format_duration ${pipeline_elapsed})"
    else
        send_notification "SUCCESS" "Pipeline completed successfully in $(_format_duration ${pipeline_elapsed})"
    fi

    exit "${test_rc}"
}

main "$@"
