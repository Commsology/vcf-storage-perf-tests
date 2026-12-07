#!/usr/bin/env bash
# lib/report-helpers.sh — CSV aggregation and report generation helpers
# Source this after 00-config.sh and lib/vm-helpers.sh

# ============================================================================
# CSV Header
# ============================================================================
CSV_HEADER="timestamp,storage_target,storage_type,datastore,policy,fio_profile,block_size,disk_size_gb,concurrency,vm_size,read_iops,read_bw_kbs,read_lat_ns,read_lat_p99_ns,write_iops,write_bw_kbs,write_lat_ns,write_lat_p99_ns,read_clat_mean_us,write_clat_mean_us"

# ============================================================================
# fio JSON → CSV Row
# ============================================================================

# Extract metrics from a fio JSON output file and format as CSV row
# Usage: fio_json_to_csv_row <json_file> <metadata_file>
fio_json_to_csv_row() {
    local json_file="$1"
    local metadata_file="$2"

    if [[ ! -f "${json_file}" ]] || [[ ! -f "${metadata_file}" ]]; then
        log_warn "Missing files for CSV row: json=${json_file}, meta=${metadata_file}"
        return 1
    fi

    # Validate JSON
    if ! jq empty "${json_file}" 2>/dev/null; then
        log_warn "Invalid fio JSON: ${json_file}"
        return 1
    fi

    # Read metadata
    local timestamp storage_target storage_type datastore policy
    local fio_profile block_size disk_size_gb concurrency vm_size
    timestamp="$(jq -r '.timestamp // empty' "${metadata_file}")"
    storage_target="$(jq -r '.storage_target // empty' "${metadata_file}")"
    storage_type="$(jq -r '.storage_type // empty' "${metadata_file}")"
    datastore="$(jq -r '.datastore // empty' "${metadata_file}")"
    policy="$(jq -r '.policy // empty' "${metadata_file}")"
    fio_profile="$(jq -r '.fio_profile // empty' "${metadata_file}")"
    block_size="$(jq -r '.block_size // empty' "${metadata_file}")"
    disk_size_gb="$(jq -r '.disk_size_gb // empty' "${metadata_file}")"
    concurrency="$(jq -r '.concurrency // empty' "${metadata_file}")"
    vm_size="$(jq -r '.vm_size // empty' "${metadata_file}")"

    # Aggregate metrics across all fio jobs
    local metrics
    metrics="$(jq -r '
        [.jobs[]] |
        {
            read_iops: (map(.read.iops) | add // 0 | floor),
            read_bw_kbs: (map(.read.bw) | add // 0 | floor),
            read_lat_ns: (if length > 0 then (map(.read.lat_ns.mean) | add / length | floor) else 0 end),
            read_lat_p99_ns: (if length > 0 then (map(.read.clat_ns.percentile."99.000000" // 0) | max) else 0 end),
            write_iops: (map(.write.iops) | add // 0 | floor),
            write_bw_kbs: (map(.write.bw) | add // 0 | floor),
            write_lat_ns: (if length > 0 then (map(.write.lat_ns.mean) | add / length | floor) else 0 end),
            write_lat_p99_ns: (if length > 0 then (map(.write.clat_ns.percentile."99.000000" // 0) | max) else 0 end),
            read_clat_mean_us: (if length > 0 then (map(.read.clat_ns.mean // 0) | add / length / 1000 | . * 100 | floor | . / 100) else 0 end),
            write_clat_mean_us: (if length > 0 then (map(.write.clat_ns.mean // 0) | add / length / 1000 | . * 100 | floor | . / 100) else 0 end)
        } |
        [.read_iops, .read_bw_kbs, .read_lat_ns, .read_lat_p99_ns,
         .write_iops, .write_bw_kbs, .write_lat_ns, .write_lat_p99_ns,
         .read_clat_mean_us, .write_clat_mean_us] |
        map(tostring) | join(",")
    ' "${json_file}" 2>/dev/null)" || {
        log_warn "Failed to extract metrics from: ${json_file}"
        return 1
    }

    echo "${timestamp},${storage_target},${storage_type},${datastore},${policy},${fio_profile},${block_size},${disk_size_gb},${concurrency},${vm_size},${metrics}"
}

# ============================================================================
# Storage Target Classification
# ============================================================================

# Classify a storage target for reporting
# Usage: classify_target <storage_type> <target_name>
classify_target() {
    local storage_type="$1"
    local target_name="$2"

    case "${storage_type}" in
        vsan)
            if [[ "${target_name}" == *dedup* ]]; then
                echo "vSAN (Dedup+Compression)"
            elif [[ "${target_name}" == *raid1* ]]; then
                echo "vSAN RAID-1"
            elif [[ "${target_name}" == *raid5* ]]; then
                echo "vSAN RAID-5"
            elif [[ "${target_name}" == *raid6* ]]; then
                echo "vSAN RAID-6"
            else
                echo "vSAN"
            fi
            ;;
        nfs)
            echo "NFS Endurance"
            ;;
        *)
            echo "${storage_type}"
            ;;
    esac
}

# Look up the IOPS/GB tier for an NFS target from the .nfs-tiers file
# Usage: get_nfs_iops_tier <target_name>
# Returns: tier value (e.g., "0.25", "2", "4", "10") or empty string
get_nfs_iops_tier() {
    local target_name="$1"
    local tiers_file="${RESULTS_DIR}/.nfs-tiers"

    if [[ ! -f "${tiers_file}" ]]; then
        return 0
    fi

    local tier
    tier="$(grep "^${target_name}=" "${tiers_file}" 2>/dev/null | head -1 | cut -d= -f2)"
    echo "${tier}"
}

# Check if the environment is vSAN ESA (Express Storage Architecture)
# Returns 0 (true) if ESA, 1 (false) otherwise
is_vsan_esa() {
    local metadata_file="${RESULTS_DIR}/.env-metadata"
    if [[ -f "${metadata_file}" ]]; then
        [[ "$(jq -r '.is_esa // false' "${metadata_file}" 2>/dev/null)" == "true" ]] && return 0
        return 1
    fi
    # Fallback: check storage-targets.txt for ESA-named policies
    grep -qi 'ESA' "${STORAGE_TARGETS_FILE}" 2>/dev/null && return 0
    return 1
}

# Load environment metadata JSON from .env-metadata file
# Returns: JSON string or empty
load_env_metadata() {
    local metadata_file="${RESULTS_DIR}/.env-metadata"
    if [[ -f "${metadata_file}" ]]; then
        cat "${metadata_file}"
    fi
}

# Return (type, description, config_detail) for a storage target
# Usage: classify_target_info <storage_type> <target_name>
# Output: tab-separated "type\tdescription\tconfig_detail"
classify_target_info() {
    local storage_type="$1"
    local target_name="$2"

    case "${storage_type}" in
        vsan)
            if [[ "${target_name}" == *dedup* ]]; then
                if [[ "${target_name}" == *raid1* ]]; then
                    printf '%s\t%s\t%s' "vSAN RAID-1 (Dedup+Comp)" \
                        "Mirrored writes with deduplication and compression enabled" \
                        "RAID-1 FTT=1, Dedup+Compression ON"
                elif [[ "${target_name}" == *raid5* ]]; then
                    printf '%s\t%s\t%s' "vSAN RAID-5 (Dedup+Comp)" \
                        "Erasure coding (3+1) with deduplication and compression enabled" \
                        "RAID-5 FTT=1, Dedup+Compression ON"
                elif [[ "${target_name}" == *raid6* ]]; then
                    printf '%s\t%s\t%s' "vSAN RAID-6 (Dedup+Comp)" \
                        "Erasure coding (4+2) with deduplication and compression enabled" \
                        "RAID-6 FTT=2, Dedup+Compression ON"
                else
                    printf '%s\t%s\t%s' "vSAN (Dedup+Comp)" \
                        "vSAN with deduplication and compression enabled" \
                        "Dedup+Compression ON"
                fi
            elif [[ "${target_name}" == *raid1* ]]; then
                local comp_desc="Dedup+Compression OFF"
                is_vsan_esa && comp_desc="Compression: always-on (ESA)"
                printf '%s\t%s\t%s' "vSAN RAID-1" \
                    "Mirrored writes across 3+ hosts, 2x storage overhead" \
                    "RAID-1 FTT=1, ${comp_desc}"
            elif [[ "${target_name}" == *raid5* ]]; then
                local comp_desc="Dedup+Compression OFF"
                is_vsan_esa && comp_desc="Compression: always-on (ESA)"
                printf '%s\t%s\t%s' "vSAN RAID-5" \
                    "Erasure coding (3+1), ~33% storage overhead" \
                    "RAID-5 FTT=1, ${comp_desc}"
            elif [[ "${target_name}" == *raid6* ]]; then
                local comp_desc="Dedup+Compression OFF"
                is_vsan_esa && comp_desc="Compression: always-on (ESA)"
                printf '%s\t%s\t%s' "vSAN RAID-6" \
                    "Erasure coding (4+2), ~50% storage overhead, tolerates 2 failures" \
                    "RAID-6 FTT=2, ${comp_desc}"
            else
                printf '%s\t%s\t%s' "vSAN" \
                    "VMware vSAN distributed storage" \
                    "Default policy"
            fi
            ;;
        nfs)
            local iops_tier=""
            # Try discovered tier from IBM Cloud API first
            iops_tier="$(get_nfs_iops_tier "${target_name}")"
            if [[ -n "${iops_tier}" ]]; then
                iops_tier="${iops_tier} IOPS/GB"
            else
                # Fall back to name-pattern matching
                case "${target_name}" in
                    *0.25*|*025*)  iops_tier="0.25 IOPS/GB" ;;
                    *2iops*|*2-iops*) iops_tier="2 IOPS/GB" ;;
                    *4iops*|*4-iops*) iops_tier="4 IOPS/GB" ;;
                    *10iops*|*10-iops*) iops_tier="10 IOPS/GB" ;;
                    *management*) iops_tier="Management share" ;;
                    *workload*)  iops_tier="Workload share" ;;
                    *) iops_tier="unknown" ;;
                esac
            fi
            printf '%s\t%s\t%s' "NFS Endurance" \
                "IBM Cloud File Storage (NFS) — ${iops_tier}" \
                "Endurance tier: ${iops_tier}"
            ;;
        *)
            printf '%s\t%s\t%s' "${storage_type}" \
                "Storage target" \
                "N/A"
            ;;
    esac
}

# ============================================================================
# Report Color Assignment
# ============================================================================

# Assign a color to a storage target for charts
# Usage: get_target_color <index>
get_target_color() {
    local index="$1"
    local -a colors=(
        "rgb(54, 162, 235)"   # Blue
        "rgb(255, 99, 132)"   # Red
        "rgb(75, 192, 192)"   # Teal
        "rgb(255, 159, 64)"   # Orange
        "rgb(153, 102, 255)"  # Purple
        "rgb(255, 205, 86)"   # Yellow
        "rgb(201, 203, 207)"  # Grey
        "rgb(0, 128, 0)"      # Green
        "rgb(128, 0, 128)"    # Dark Purple
        "rgb(0, 128, 128)"    # Dark Teal
    )
    echo "${colors[$(( index % ${#colors[@]} ))]}"
}

# ============================================================================
# Ranking Helper
# ============================================================================

# Rank storage targets by a given metric
# Usage: rank_by_metric <csv_file> <metric_column> <order:asc|desc>
rank_by_metric() {
    local csv_file="$1"
    local metric_col="$2"
    local order="${3:-desc}"

    local sort_flag="-rn"  # desc numeric
    if [[ "${order}" == "asc" ]]; then
        sort_flag="-n"
    fi

    # Skip header, sort by the specified column
    tail -n +2 "${csv_file}" | sort -t',' -k"${metric_col}" ${sort_flag}
}

# ============================================================================
# Weighted Composite Ranking
# ============================================================================
# Dimensions:
#   Random IOPS:    random-rw.fio/4k  → read_iops($11) + write_iops($15)   weight=40%
#   Sequential BW:  sequential-rw.fio/1m → (read_bw($12) + write_bw($16)) KiB/s → MiB/s  weight=30%
#   Mixed IOPS:     mixed-70-30.fio/4k → read_iops($11) + write_iops($15)   weight=20%
#   p99 Latency:    random-rw.fio/4k  → avg(read_p99($14), write_p99($18)) ns  weight=10% (lower=better)

# Compute weighted composite ranking data as a temp CSV
# Output format: target,classification,rand_iops,seq_bw_mibs,mixed_iops,p99_lat_ns,rand_score,bw_score,mixed_score,lat_score,composite
# Usage: compute_composite_ranking <csv_file> <output_file>
compute_composite_ranking() {
    local csv_file="$1"
    local out_file="$2"

    # Use awk to extract per-target metrics for the 3 workload keys, then normalize and score
    awk -F',' '
    NR == 1 { next }  # skip header
    {
        target = $2
        stype  = $3
        profile = $6
        bs     = $7

        if (profile == "random-rw.fio" && bs == "4k") {
            rand_iops[target] = $11 + $15
            # p99 latency: average of read and write p99 (in nanoseconds)
            rand_p99[target] = ($14 + $18) / 2
            types[target] = stype
        }
        if (profile == "sequential-rw.fio" && bs == "1m") {
            # BW in KiB/s → MiB/s
            seq_bw[target] = ($12 + $16) / 1024
            types[target] = stype
        }
        if (profile == "mixed-70-30.fio" && bs == "4k") {
            mixed_iops[target] = $11 + $15
            types[target] = stype
        }
    }
    END {
        # Find best values across all targets
        best_rand = 0; best_bw = 0; best_mixed = 0; best_lat = 999999999999
        best_rand_iops_for_lat = 0

        for (t in types) {
            if (rand_iops[t]+0 > best_rand) best_rand = rand_iops[t]+0
            if (seq_bw[t]+0 > best_bw) best_bw = seq_bw[t]+0
            if (mixed_iops[t]+0 > best_mixed) best_mixed = mixed_iops[t]+0
            if (rand_p99[t]+0 > 0 && rand_p99[t]+0 < best_lat) {
                best_lat = rand_p99[t]+0
            }
        }
        # For latency IOPS-adjustment: best rand_iops
        best_rand_iops_for_lat = best_rand

        # Normalize and compute composite
        print "target,classification,rand_iops,seq_bw_mibs,mixed_iops,p99_lat_ns,rand_score,bw_score,mixed_score,lat_score,composite"
        for (t in types) {
            # Raw values (default 0 if missing)
            ri = rand_iops[t]+0
            bw = seq_bw[t]+0
            mi = mixed_iops[t]+0
            lat = rand_p99[t]+0

            # Normalize higher-is-better: (value / best) * 100
            rs = (best_rand > 0)  ? (ri / best_rand) * 100  : 0
            bs = (best_bw > 0)    ? (bw / best_bw) * 100    : 0
            ms = (best_mixed > 0) ? (mi / best_mixed) * 100 : 0

            # Normalize latency: lower-is-better with IOPS-ratio adjustment
            # (best_lat / target_lat) * 100 * (target_iops / best_iops)
            if (lat > 0 && best_rand_iops_for_lat > 0) {
                iops_ratio = ri / best_rand_iops_for_lat
                ls = (best_lat / lat) * 100 * iops_ratio
                if (ls > 100) ls = 100
            } else {
                ls = 0
            }

            # Weighted composite
            composite = 0.4 * rs + 0.3 * bs + 0.2 * ms + 0.1 * ls

            printf "%s,%s,%.0f,%.1f,%.0f,%.0f,%.1f,%.1f,%.1f,%.1f,%.1f\n", \
                t, types[t], ri, bw, mi, lat, rs, bs, ms, ls, composite
        }
    }
    ' "${csv_file}" | { read -r header; echo "${header}"; sort -t',' -k11 -rn; } > "${out_file}"
}

# ============================================================================
# HTML Report Generation
# ============================================================================

# Generate Chart.js configuration for a metric comparison
# Usage: generate_chart_config <title> <labels_json> <datasets_json>
generate_chart_config() {
    local title="$1"
    local labels="$2"
    local datasets="$3"

    cat <<CHARTEOF
{
    type: 'bar',
    data: {
        labels: ${labels},
        datasets: ${datasets}
    },
    options: {
        responsive: true,
        plugins: {
            title: { display: true, text: '${title}' },
            legend: { position: 'top' }
        },
        scales: {
            y: { beginAtZero: true }
        }
    }
}
CHARTEOF
}

# Generate the HTML report header
# Usage: html_header <title>
html_header() {
    local title="$1"
    cat <<HTMLEOF
<!DOCTYPE html>
<html lang="en">
<head>
    <meta charset="UTF-8">
    <meta name="viewport" content="width=device-width, initial-scale=1.0">
    <title>${title}</title>
    <script src="https://cdn.jsdelivr.net/npm/chart.js"></script>
    <style>
        body {
            font-family: -apple-system, BlinkMacSystemFont, 'Segoe UI', Roboto, sans-serif;
            margin: 0; padding: 20px;
            background: #f5f5f5; color: #333;
        }
        .container { max-width: 1400px; margin: 0 auto; }
        h1 { color: #1a1a2e; border-bottom: 3px solid #16213e; padding-bottom: 10px; }
        h2 { color: #16213e; margin-top: 40px; }
        .summary { background: #fff; border-radius: 8px; padding: 20px; margin: 20px 0; box-shadow: 0 2px 4px rgba(0,0,0,0.1); }
        .chart-container { background: #fff; border-radius: 8px; padding: 20px; margin: 20px 0; box-shadow: 0 2px 4px rgba(0,0,0,0.1); }
        canvas { max-height: 400px; }
        table { border-collapse: collapse; width: 100%; margin: 20px 0; }
        th, td { border: 1px solid #ddd; padding: 8px 12px; text-align: right; }
        th { background: #16213e; color: #fff; }
        tr:nth-child(even) { background: #f2f2f2; }
        tr:hover { background: #e0e0e0; }
        td:first-child, th:first-child { text-align: left; }
        .rank-1 { font-weight: bold; color: #27ae60; }
        .rank-2 { color: #2980b9; }
        .rank-3 { color: #8e44ad; }
        .metadata { font-size: 0.85em; color: #666; }
        .footer { margin-top: 40px; padding-top: 10px; border-top: 1px solid #ddd; font-size: 0.85em; color: #999; }
    </style>
</head>
<body>
<div class="container">
    <h1>${title}</h1>
HTMLEOF
}

# Generate the HTML report footer
html_footer() {
    cat <<'HTMLEOF'
    <div class="footer">
        <p>Generated by vcf-storage-perf-tests</p>
    </div>
</div>
</body>
</html>
HTMLEOF
}

# ============================================================================
# Markdown Report Generation
# ============================================================================

# Convert a CSV file to a Markdown table
# Usage: csv_to_markdown_table <csv_file> [max_rows]
csv_to_markdown_table() {
    local csv_file="$1"
    local max_rows="${2:-0}"

    if [[ ! -f "${csv_file}" ]]; then
        echo "(no data)"
        return
    fi

    local line_num=0
    while IFS= read -r line; do
        line_num=$(( line_num + 1 ))

        # Convert commas to pipes
        local row
        row="| $(echo "${line}" | sed 's/,/ | /g') |"
        echo "${row}"

        # Add separator after header
        if (( line_num == 1 )); then
            local cols
            cols="$(echo "${line}" | awk -F',' '{print NF}')"
            local sep="|"
            for (( i=0; i<cols; i++ )); do
                sep+=" --- |"
            done
            echo "${sep}"
        fi

        # Stop at max rows
        if (( max_rows > 0 && line_num > max_rows )); then
            break
        fi
    done < "${csv_file}"
}

# ============================================================================
# XLSX Generation (via Python if available)
# ============================================================================

# Generate XLSX from CSV using Python + openpyxl
# Usage: csv_to_xlsx <csv_file> <xlsx_file>
csv_to_xlsx() {
    local csv_file="$1"
    local xlsx_file="$2"

    if ! command -v python3 &>/dev/null; then
        log_warn "python3 not found — skipping XLSX generation"
        return 1
    fi

    python3 -c "
import sys, csv
try:
    from openpyxl import Workbook
    from openpyxl.styles import Font, PatternFill, Alignment, Border, Side
except ImportError:
    print('openpyxl not installed — skipping XLSX generation', file=sys.stderr)
    sys.exit(1)

wb = Workbook()
ws = wb.active
ws.title = 'Performance Results'

header_font = Font(bold=True, color='FFFFFF')
header_fill = PatternFill(start_color='16213E', end_color='16213E', fill_type='solid')
thin_border = Border(
    left=Side(style='thin'), right=Side(style='thin'),
    top=Side(style='thin'), bottom=Side(style='thin')
)

with open('${csv_file}', 'r') as f:
    reader = csv.reader(f)
    for row_idx, row in enumerate(reader, 1):
        for col_idx, value in enumerate(row, 1):
            cell = ws.cell(row=row_idx, column=col_idx, value=value)
            cell.border = thin_border
            if row_idx == 1:
                cell.font = header_font
                cell.fill = header_fill
                cell.alignment = Alignment(horizontal='center')
            else:
                # Try to convert numeric values
                try:
                    cell.value = float(value)
                except ValueError:
                    pass

# Auto-adjust column widths
for col in ws.columns:
    max_len = max(len(str(cell.value or '')) for cell in col)
    ws.column_dimensions[col[0].column_letter].width = min(max_len + 2, 30)

wb.save('${xlsx_file}')
print('XLSX generated: ${xlsx_file}')
" 2>&1 || {
        log_warn "XLSX generation failed"
        return 1
    }
}

# ============================================================================
# Interactive HTML Main Report (ODF-style)
# ============================================================================

# Generate interactive HTML report with filter dropdowns and dynamic charts
# Usage: generate_main_html_report <csv_file> <html_file>
generate_main_html_report() {
    local csv_file="$1"
    local html_file="$2"

    if ! command -v python3 &>/dev/null; then
        log_error "python3 required for HTML report generation"
        return 1
    fi

    local timestamp
    timestamp="$(date -u '+%Y-%m-%d %H:%M:%S UTC')"
    local result_count
    result_count="$(tail -n +2 "${csv_file}" | wc -l | tr -d ' ')"

    # Use Python to convert CSV → JSON
    local json_data
    json_data="$(python3 -c "
import csv, json, sys

rows = []
with open('${csv_file}', 'r') as f:
    reader = csv.DictReader(f)
    for row in reader:
        obj = {}
        for k, v in row.items():
            try:
                if '.' in v:
                    obj[k] = float(v)
                else:
                    obj[k] = int(v)
            except (ValueError, TypeError):
                obj[k] = v
        rows.append(obj)

json.dump(rows, sys.stdout, separators=(',', ':'))
" 2>/dev/null)" || {
        log_error "Failed to convert CSV to JSON"
        return 1
    }

    cat > "${html_file}" <<'MAINHTML_TOP'
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width, initial-scale=1.0">
<title>VCF Storage Performance Report</title>
<script src="https://cdn.jsdelivr.net/npm/chart.js@4"></script>
<style>
*{box-sizing:border-box;margin:0;padding:0}
body{font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',Roboto,sans-serif;background:#f0f2f5;color:#333}
.header{background:linear-gradient(135deg,#1a1a2e 0%,#16213e 100%);color:#fff;padding:30px 40px}
.header h1{font-size:1.8em;font-weight:600}
.header .meta{font-size:0.9em;opacity:0.8;margin-top:8px}
.container{max-width:1500px;margin:0 auto;padding:20px}
.filter-bar{background:#fff;border-radius:8px;padding:16px 20px;margin:20px 0;box-shadow:0 2px 4px rgba(0,0,0,0.08);display:flex;flex-wrap:wrap;gap:12px;align-items:center}
.filter-bar label{font-size:0.85em;font-weight:600;color:#555}
.filter-bar select{padding:6px 10px;border:1px solid #ddd;border-radius:4px;font-size:0.85em;background:#fff;min-width:140px}
.filter-bar .filter-group{display:flex;flex-direction:column;gap:2px}
.chart-grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(600px,1fr));gap:20px;margin:20px 0}
.card{background:#fff;border-radius:8px;padding:20px;box-shadow:0 2px 4px rgba(0,0,0,0.08)}
.card h3{font-size:1em;color:#16213e;margin-bottom:12px}
canvas{max-height:350px}
.data-table-wrap{background:#fff;border-radius:8px;padding:20px;margin:20px 0;box-shadow:0 2px 4px rgba(0,0,0,0.08);overflow-x:auto;max-height:600px;overflow-y:auto}
.data-table-wrap h3{font-size:1em;color:#16213e;margin-bottom:12px;position:sticky;top:0;background:#fff;padding-bottom:8px}
table{border-collapse:collapse;width:100%;font-size:0.82em}
th,td{border:1px solid #e0e0e0;padding:6px 10px;text-align:right;white-space:nowrap}
th{background:#16213e;color:#fff;position:sticky;top:0;z-index:1}
td:first-child,th:first-child,td:nth-child(2),th:nth-child(2){text-align:left}
tr:nth-child(even){background:#f8f9fa}
tr:hover{background:#e8edf2}
.footer{text-align:center;padding:20px;font-size:0.8em;color:#999;margin-top:20px}
.summary-cards{display:grid;grid-template-columns:repeat(auto-fit,minmax(200px,1fr));gap:12px;margin:20px 0}
.summary-card{background:#fff;border-radius:8px;padding:16px;box-shadow:0 2px 4px rgba(0,0,0,0.08);text-align:center}
.summary-card .value{font-size:1.6em;font-weight:700;color:#16213e}
.summary-card .label{font-size:0.8em;color:#888;margin-top:4px}
</style>
</head>
<body>
<div class="header">
    <h1>VCF Storage Performance Report</h1>
MAINHTML_TOP

    # Inject metadata line
    local meta_line="Generated: ${timestamp} &mdash; ${result_count} results"
    [[ -n "${RUN_ID:-}" ]] && meta_line+=" &mdash; Run: ${RUN_ID}"
    echo "    <div class=\"meta\">${meta_line}</div>" >> "${html_file}"

    cat >> "${html_file}" <<'MAINHTML_MID'
</div>
<div class="container">

<!-- Test Environment -->
<div class="card" id="envSection" style="display:none">
    <h2 style="font-size:1.2em;color:#16213e;margin-bottom:12px">Test Environment</h2>
    <div id="envContent"></div>
</div>

<!-- Filter Bar -->
<div class="filter-bar" id="filterBar">
    <div class="filter-group"><label>Storage Target</label><select id="f_target"><option value="">All</option></select></div>
    <div class="filter-group"><label>Storage Type</label><select id="f_type"><option value="">All</option></select></div>
    <div class="filter-group"><label>FIO Profile</label><select id="f_profile"><option value="">All</option></select></div>
    <div class="filter-group"><label>Block Size</label><select id="f_bs"><option value="">All</option></select></div>
    <div class="filter-group"><label>Disk Size (GB)</label><select id="f_disk"><option value="">All</option></select></div>
    <div class="filter-group"><label>Concurrency</label><select id="f_conc"><option value="">All</option></select></div>
</div>

<!-- Summary Cards -->
<div class="summary-cards" id="summaryCards"></div>

<!-- Chart Grid -->
<div class="chart-grid">
    <div class="card"><h3>Read/Write IOPS by Storage Target</h3><canvas id="iopsChart"></canvas></div>
    <div class="card"><h3>Throughput (MiB/s) by Storage Target</h3><canvas id="bwChart"></canvas></div>
    <div class="card"><h3>Average Latency (ms) by Storage Target</h3><canvas id="avgLatChart"></canvas></div>
    <div class="card"><h3>p99 Latency (ms) by Storage Target</h3><canvas id="p99LatChart"></canvas></div>
</div>

<!-- Data Table -->
<div class="data-table-wrap">
    <h3>Raw Results (<span id="rowCount">0</span> rows)</h3>
    <table id="dataTable">
        <thead><tr>
            <th>Storage Target</th><th>Type</th><th>Profile</th><th>Block Size</th>
            <th>Disk GB</th><th>Concurrency</th><th>Read IOPS</th><th>Write IOPS</th>
            <th>Read BW MiB/s</th><th>Write BW MiB/s</th>
            <th>Read Lat ms</th><th>Write Lat ms</th>
            <th>Read p99 ms</th><th>Write p99 ms</th>
        </tr></thead>
        <tbody id="dataBody"></tbody>
    </table>
</div>

<div class="footer">Generated by vcf-storage-perf-tests</div>
</div>

<script>
MAINHTML_MID

    # Inject the JSON data
    echo "const DATA = ${json_data};" >> "${html_file}"

    # Inject environment metadata
    local env_json
    env_json="$(load_env_metadata)"
    if [[ -n "${env_json}" ]]; then
        echo "const ENV_META = ${env_json};" >> "${html_file}"
    else
        echo "const ENV_META = null;" >> "${html_file}"
    fi

    cat >> "${html_file}" <<'MAINHTML_JS'

// Color palette
const COLORS = [
    'rgba(54,162,235,0.7)', 'rgba(255,99,132,0.7)', 'rgba(75,192,192,0.7)',
    'rgba(255,159,64,0.7)', 'rgba(153,102,255,0.7)', 'rgba(255,205,86,0.7)',
    'rgba(201,203,207,0.7)', 'rgba(0,128,0,0.7)', 'rgba(128,0,128,0.7)', 'rgba(0,128,128,0.7)'
];
const BORDER_COLORS = COLORS.map(c => c.replace('0.7', '1'));

// Filter state
const filters = {
    f_target: '', f_type: '', f_profile: '', f_bs: '', f_disk: '', f_conc: ''
};

// Populate filter dropdowns
function populateFilters() {
    const fields = {
        f_target: 'storage_target', f_type: 'storage_type',
        f_profile: 'fio_profile', f_bs: 'block_size',
        f_disk: 'disk_size_gb', f_conc: 'concurrency'
    };
    for (const [selId, key] of Object.entries(fields)) {
        const sel = document.getElementById(selId);
        const vals = [...new Set(DATA.map(r => String(r[key])))].sort();
        vals.forEach(v => {
            const opt = document.createElement('option');
            opt.value = v; opt.textContent = v;
            sel.appendChild(opt);
        });
        sel.addEventListener('change', () => { filters[selId] = sel.value; update(); });
    }
}

function getFiltered() {
    return DATA.filter(r =>
        (!filters.f_target || String(r.storage_target) === filters.f_target) &&
        (!filters.f_type || String(r.storage_type) === filters.f_type) &&
        (!filters.f_profile || String(r.fio_profile) === filters.f_profile) &&
        (!filters.f_bs || String(r.block_size) === filters.f_bs) &&
        (!filters.f_disk || String(r.disk_size_gb) == filters.f_disk) &&
        (!filters.f_conc || String(r.concurrency) == filters.f_conc)
    );
}

// Aggregate by storage_target
function aggregate(rows) {
    const byTarget = {};
    rows.forEach(r => {
        const t = r.storage_target;
        if (!byTarget[t]) byTarget[t] = { rows: [], type: r.storage_type };
        byTarget[t].rows.push(r);
    });
    const results = [];
    for (const [target, info] of Object.entries(byTarget)) {
        const rs = info.rows;
        const n = rs.length;
        results.push({
            target,
            type: info.type,
            n,
            avg_read_iops: rs.reduce((s, r) => s + (r.read_iops || 0), 0) / n,
            avg_write_iops: rs.reduce((s, r) => s + (r.write_iops || 0), 0) / n,
            avg_read_bw: rs.reduce((s, r) => s + (r.read_bw_kbs || 0), 0) / n / 1024,
            avg_write_bw: rs.reduce((s, r) => s + (r.write_bw_kbs || 0), 0) / n / 1024,
            avg_read_lat: rs.reduce((s, r) => s + (r.read_clat_mean_us || 0), 0) / n / 1000,
            avg_write_lat: rs.reduce((s, r) => s + (r.write_clat_mean_us || 0), 0) / n / 1000,
            avg_read_p99: rs.reduce((s, r) => s + (r.read_lat_p99_ns || 0), 0) / n / 1e6,
            avg_write_p99: rs.reduce((s, r) => s + (r.write_lat_p99_ns || 0), 0) / n / 1e6
        });
    }
    return results;
}

// Charts
let charts = {};
function makeOrUpdate(id, config) {
    if (charts[id]) { charts[id].destroy(); }
    charts[id] = new Chart(document.getElementById(id), config);
}

function buildBarChart(id, agg, readKey, writeKey, ylabel, sortDesc) {
    const sorted = [...agg].sort((a, b) => sortDesc
        ? ((b[readKey] + b[writeKey]) - (a[readKey] + a[writeKey]))
        : ((a[readKey] + a[writeKey]) - (b[readKey] + b[writeKey])));
    const labels = sorted.map(a => a.target);
    makeOrUpdate(id, {
        type: 'bar',
        data: {
            labels,
            datasets: [
                { label: 'Read', data: sorted.map(a => +a[readKey].toFixed(2)), backgroundColor: 'rgba(54,162,235,0.7)', borderColor: 'rgba(54,162,235,1)', borderWidth: 1 },
                { label: 'Write', data: sorted.map(a => +a[writeKey].toFixed(2)), backgroundColor: 'rgba(255,99,132,0.7)', borderColor: 'rgba(255,99,132,1)', borderWidth: 1 }
            ]
        },
        options: {
            responsive: true,
            plugins: { legend: { position: 'top' } },
            scales: { y: { beginAtZero: true, title: { display: true, text: ylabel } } }
        }
    });
}

function updateSummary(rows, agg) {
    const el = document.getElementById('summaryCards');
    const totalTargets = agg.length;
    const profiles = new Set(rows.map(r => r.fio_profile));
    el.innerHTML = `
        <div class="summary-card"><div class="value">${rows.length}</div><div class="label">Results</div></div>
        <div class="summary-card"><div class="value">${totalTargets}</div><div class="label">Storage Targets</div></div>
        <div class="summary-card"><div class="value">${profiles.size}</div><div class="label">FIO Profiles</div></div>
        <div class="summary-card"><div class="value">${[...new Set(rows.map(r=>r.block_size))].join(', ')}</div><div class="label">Block Sizes</div></div>
    `;
}

function updateTable(rows) {
    const body = document.getElementById('dataBody');
    const fmt = (v, d) => typeof v === 'number' ? v.toFixed(d) : v;
    body.innerHTML = rows.map(r => `<tr>
        <td>${r.storage_target}</td><td>${r.storage_type}</td><td>${r.fio_profile}</td><td>${r.block_size}</td>
        <td>${r.disk_size_gb}</td><td>${r.concurrency}</td>
        <td>${fmt(r.read_iops,0)}</td><td>${fmt(r.write_iops,0)}</td>
        <td>${fmt((r.read_bw_kbs||0)/1024,1)}</td><td>${fmt((r.write_bw_kbs||0)/1024,1)}</td>
        <td>${fmt((r.read_clat_mean_us||0)/1000,2)}</td><td>${fmt((r.write_clat_mean_us||0)/1000,2)}</td>
        <td>${fmt((r.read_lat_p99_ns||0)/1e6,2)}</td><td>${fmt((r.write_lat_p99_ns||0)/1e6,2)}</td>
    </tr>`).join('');
    document.getElementById('rowCount').textContent = rows.length;
}

function update() {
    const rows = getFiltered();
    const agg = aggregate(rows);
    updateSummary(rows, agg);
    buildBarChart('iopsChart', agg, 'avg_read_iops', 'avg_write_iops', 'IOPS', true);
    buildBarChart('bwChart', agg, 'avg_read_bw', 'avg_write_bw', 'MiB/s', true);
    buildBarChart('avgLatChart', agg, 'avg_read_lat', 'avg_write_lat', 'ms', false);
    buildBarChart('p99LatChart', agg, 'avg_read_p99', 'avg_write_p99', 'ms', false);
    updateTable(rows);
}

// Render environment info
(function() {
    if (!ENV_META || !ENV_META.vcenter) return;
    const el = document.getElementById('envSection');
    const content = document.getElementById('envContent');
    el.style.display = 'block';
    const vc = ENV_META.vcenter;
    const hs = ENV_META.host_specs || {};
    const vm = ENV_META.test_vm || {};
    const vsanDs = (ENV_META.vsan_datastores || []).map(d => d.name + ' (' + d.capacity_gb + ' GB)').join(', ') || 'N/A';
    const nfsDs = (ENV_META.nfs_datastores || []).map(d => d.name + ' (' + d.capacity_gb + ' GB)').join(', ') || 'N/A';
    content.innerHTML = '<div style="display:grid;grid-template-columns:repeat(auto-fit,minmax(300px,1fr));gap:16px">' +
        '<div><h3 style="font-size:0.95em;color:#16213e;margin-bottom:8px">Infrastructure</h3>' +
        '<table style="font-size:0.85em"><tbody>' +
        '<tr><td style="font-weight:600;padding-right:12px">vCenter</td><td>' + (vc.name || '') + ' ' + (vc.version || '') + ' (build ' + (vc.build || '') + ')</td></tr>' +
        '<tr><td style="font-weight:600">Cluster</td><td>' + (ENV_META.cluster || '') + '</td></tr>' +
        '<tr><td style="font-weight:600">Hosts</td><td>' + (ENV_META.host_count || 0) + '</td></tr>' +
        '<tr><td style="font-weight:600">ESXi</td><td>' + (hs.esxi_version || '') + '</td></tr>' +
        '<tr><td style="font-weight:600">Server</td><td>' + (hs.vendor || '') + ' ' + (hs.model || '') + '</td></tr>' +
        '<tr><td style="font-weight:600">CPU</td><td>' + (hs.cpu_model || '') + ' (' + (hs.cpu_cores || 0) + 'C/' + (hs.cpu_threads || 0) + 'T)</td></tr>' +
        '<tr><td style="font-weight:600">RAM</td><td>' + (hs.ram_gb || 0) + ' GB</td></tr>' +
        '</tbody></table></div>' +
        '<div><h3 style="font-size:0.95em;color:#16213e;margin-bottom:8px">Storage</h3>' +
        '<table style="font-size:0.85em"><tbody>' +
        '<tr><td style="font-weight:600;padding-right:12px">vSAN</td><td>' + vsanDs + '</td></tr>' +
        '<tr><td style="font-weight:600">NFS</td><td>' + nfsDs + '</td></tr>' +
        '<tr><td style="font-weight:600">vSAN ESA</td><td>' + (ENV_META.is_esa ? 'Yes' : 'No') + '</td></tr>' +
        '</tbody></table></div>' +
        '<div><h3 style="font-size:0.95em;color:#16213e;margin-bottom:8px">Test VM</h3>' +
        '<table style="font-size:0.85em"><tbody>' +
        '<tr><td style="font-weight:600;padding-right:12px">Size</td><td>' + (vm.size || '') + ' (' + (vm.vcpu || 0) + ' vCPU, ' + (vm.memory_mb || 0) + ' MB)</td></tr>' +
        '<tr><td style="font-weight:600">fio runtime</td><td>' + (vm.fio_runtime || '') + '</td></tr>' +
        '<tr><td style="font-weight:600">fio iodepth</td><td>' + (vm.fio_iodepth || 0) + '</td></tr>' +
        '<tr><td style="font-weight:600">fio file size</td><td>' + (vm.fio_file_size || '') + '</td></tr>' +
        '</tbody></table></div></div>';
})();

populateFilters();
update();
</script>
</body>
</html>
MAINHTML_JS

    log_info "Interactive HTML report generated: ${html_file}"
}

# ============================================================================
# Interactive HTML Ranking Report (ODF-style)
# ============================================================================

# Generate ranking HTML report with methodology, composite scores, per-workload charts
# Usage: generate_ranking_html_report <csv_file> <ranking_csv_file> <html_file>
generate_ranking_html_report() {
    local csv_file="$1"
    local rank_file="$2"
    local html_file="$3"

    if ! command -v python3 &>/dev/null; then
        log_error "python3 required for ranking report generation"
        return 1
    fi

    local timestamp
    timestamp="$(date -u '+%Y-%m-%d %H:%M:%S UTC')"

    # Convert ranking CSV + raw CSV to JSON via Python
    local ranking_json
    ranking_json="$(python3 -c "
import csv, json, sys

# Read ranking data
rankings = []
with open('${rank_file}', 'r') as f:
    reader = csv.DictReader(f)
    for row in reader:
        obj = {}
        for k, v in row.items():
            try:
                if '.' in v:
                    obj[k] = float(v)
                else:
                    obj[k] = int(v)
            except (ValueError, TypeError):
                obj[k] = v
        rankings.append(obj)

# Sort by composite descending
rankings.sort(key=lambda r: r.get('composite', 0), reverse=True)

# Read raw data for per-workload detail
raw = []
with open('${csv_file}', 'r') as f:
    reader = csv.DictReader(f)
    for row in reader:
        obj = {}
        for k, v in row.items():
            try:
                if '.' in v:
                    obj[k] = float(v)
                else:
                    obj[k] = int(v)
            except (ValueError, TypeError):
                obj[k] = v
        raw.append(obj)

json.dump({'rankings': rankings, 'raw': raw}, sys.stdout, separators=(',', ':'))
" 2>/dev/null)" || {
        log_error "Failed to convert ranking data to JSON"
        return 1
    }

    # Build target info table via bash (classify_target_info)
    local target_info_json="["
    local first_target=true
    local targets
    targets="$(tail -n +2 "${rank_file}" | cut -d',' -f1 | sort -u)"
    while IFS= read -r target; do
        [[ -z "${target}" ]] && continue
        local stype
        stype="$(tail -n +2 "${rank_file}" | awk -F',' -v t="${target}" '$1==t {print $2; exit}')"
        local info
        info="$(classify_target_info "${stype}" "${target}")"
        local info_type info_desc info_detail
        info_type="$(echo "${info}" | cut -f1)"
        info_desc="$(echo "${info}" | cut -f2)"
        info_detail="$(echo "${info}" | cut -f3)"
        if ! ${first_target}; then target_info_json+=","; fi
        first_target=false
        # Escape any quotes in values
        target_info_json+="{\"target\":\"${target}\",\"type\":\"${info_type}\",\"description\":\"${info_desc}\",\"detail\":\"${info_detail}\"}"
    done <<< "${targets}"
    target_info_json+="]"

    cat > "${html_file}" <<'RANKHTML_TOP'
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width, initial-scale=1.0">
<title>VCF Storage Performance Rankings</title>
<script src="https://cdn.jsdelivr.net/npm/chart.js@4"></script>
<style>
*{box-sizing:border-box;margin:0;padding:0}
body{font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',Roboto,sans-serif;background:#f0f2f5;color:#333}
.header{background:linear-gradient(135deg,#1a1a2e 0%,#16213e 100%);color:#fff;padding:30px 40px}
.header h1{font-size:1.8em;font-weight:600}
.header .meta{font-size:0.9em;opacity:0.8;margin-top:8px}
.container{max-width:1400px;margin:0 auto;padding:20px}
.card{background:#fff;border-radius:8px;padding:20px;margin:20px 0;box-shadow:0 2px 4px rgba(0,0,0,0.08)}
.card h2{font-size:1.2em;color:#16213e;margin-bottom:12px}
.card h3{font-size:1em;color:#16213e;margin:16px 0 8px 0}
table{border-collapse:collapse;width:100%;font-size:0.85em;margin:10px 0}
th,td{border:1px solid #e0e0e0;padding:8px 12px;text-align:right}
th{background:#16213e;color:#fff}
td:first-child,th:first-child,td:nth-child(2),th:nth-child(2){text-align:left}
tr:nth-child(even){background:#f8f9fa}
tr:hover{background:#e8edf2}
.rank-1{font-weight:bold;background:#e8f5e9 !important}
.rank-2{background:#e3f2fd !important}
.rank-3{background:#f3e5f5 !important}
.badge{display:inline-block;padding:2px 8px;border-radius:10px;font-size:0.75em;background:#e0e0e0;color:#555;margin-left:4px}
.chart-container{margin:16px 0}
canvas{max-height:400px}
.collapsible{cursor:pointer;user-select:none}
.collapsible::before{content:'[+] ';font-family:monospace;color:#16213e}
.collapsible.open::before{content:'[-] '}
.collapse-content{display:none;padding-top:10px}
.collapse-content.show{display:block}
.chart-grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(600px,1fr));gap:20px;margin:16px 0}
.method-list{margin:10px 0 10px 20px;line-height:1.8}
.method-list code{background:#f0f0f0;padding:2px 6px;border-radius:3px;font-size:0.9em}
.footer{text-align:center;padding:20px;font-size:0.8em;color:#999;margin-top:20px}
.info-table td{text-align:left}
.info-table th{text-align:left}
</style>
</head>
<body>
<div class="header">
    <h1>VCF Storage Performance Rankings</h1>
RANKHTML_TOP

    local rank_meta_line="Generated: ${timestamp}"
    [[ -n "${RUN_ID:-}" ]] && rank_meta_line+=" &mdash; Run: ${RUN_ID}"
    echo "    <div class=\"meta\">${rank_meta_line}</div>" >> "${html_file}"

    cat >> "${html_file}" <<'RANKHTML_MID'
</div>
<div class="container">

<!-- Test Environment -->
<div class="card" id="envSection" style="display:none">
    <h2 class="collapsible open" onclick="toggleCollapse(this)">Test Environment</h2>
    <div class="collapse-content show" id="envContent"></div>
</div>

<!-- Methodology -->
<div class="card">
    <h2 class="collapsible open" onclick="toggleCollapse(this)">How This Report Works</h2>
    <div class="collapse-content show">
        <p>Each storage target is scored across <strong>4 performance dimensions</strong> using specific fio workloads.
        Scores are normalized so the best performer in each dimension receives 100 points.
        A weighted composite score determines the overall ranking.</p>

        <table style="max-width:700px;margin:16px 0">
            <tr><th>Dimension</th><th>Workload</th><th>Metric</th><th>Weight</th></tr>
            <tr><td>Random IOPS</td><td>random-rw / 4k</td><td>read_iops + write_iops</td><td><span class="badge">40%</span></td></tr>
            <tr><td>Sequential BW</td><td>sequential-rw / 1m</td><td>(read_bw + write_bw) MiB/s</td><td><span class="badge">30%</span></td></tr>
            <tr><td>Mixed IOPS</td><td>mixed-70-30 / 4k</td><td>read_iops + write_iops</td><td><span class="badge">20%</span></td></tr>
            <tr><td>p99 Latency</td><td>random-rw / 4k</td><td>avg(read_p99, write_p99)</td><td><span class="badge">10%</span></td></tr>
        </table>

        <h3>Normalization</h3>
        <ul class="method-list">
            <li><strong>Higher-is-better</strong> (IOPS, BW): <code>(value / best_value) &times; 100</code></li>
            <li><strong>Lower-is-better</strong> (latency): <code>(best_value / value) &times; 100 &times; (target_iops / best_iops)</code></li>
        </ul>
        <p>The IOPS-ratio adjustment on latency prevents low-throughput targets from gaming the latency score.
        The final composite is a weighted sum of the 4 normalized scores.</p>
    </div>
</div>

<!-- About the Storage Targets -->
<div class="card">
    <h2 class="collapsible open" onclick="toggleCollapse(this)">About the Storage Targets</h2>
    <div class="collapse-content show" id="targetInfoSection"></div>
</div>

<!-- About the Workloads -->
<div class="card">
    <h2 class="collapsible" onclick="toggleCollapse(this)">About the Workloads</h2>
    <div class="collapse-content">
        <table class="info-table" style="max-width:900px">
            <tr><th>Workload</th><th>Block Size</th><th>Description</th></tr>
            <tr><td>random-rw.fio / 4k</td><td>4K</td><td>Random read/write with small blocks &mdash; measures raw IOPS capability, typical of database and OLTP workloads</td></tr>
            <tr><td>sequential-rw.fio / 1m</td><td>1M</td><td>Sequential read/write with large blocks &mdash; measures throughput, typical of backup, ETL, and streaming workloads</td></tr>
            <tr><td>mixed-70-30.fio / 4k</td><td>4K</td><td>70% read / 30% write random I/O &mdash; simulates typical mixed application workloads</td></tr>
        </table>
    </div>
</div>

<!-- Composite Ranking -->
<div class="card">
    <h2>Overall Composite Ranking</h2>
    <table id="compositeTable">
        <thead><tr>
            <th>Rank</th><th>Storage Target</th><th>Type</th>
            <th>Random IOPS <span class="badge">40%</span></th>
            <th>Seq BW <span class="badge">30%</span></th>
            <th>Mixed IOPS <span class="badge">20%</span></th>
            <th>p99 Latency <span class="badge">10%</span></th>
            <th>Composite</th>
        </tr></thead>
        <tbody id="compositeBody"></tbody>
    </table>

    <div class="chart-container">
        <canvas id="compositeChart"></canvas>
    </div>
</div>

<!-- Per-Workload Breakdown -->
<div class="card">
    <h2 class="collapsible open" onclick="toggleCollapse(this)">Per-Workload Breakdown</h2>
    <div class="collapse-content show">
        <div class="chart-grid" id="workloadCharts"></div>

        <h3>Random 4K IOPS (read + write)</h3>
        <table><thead><tr><th>Rank</th><th>Storage Target</th><th>Type</th><th>Read IOPS</th><th>Write IOPS</th><th>Total</th><th>Score</th></tr></thead>
        <tbody id="randTable"></tbody></table>

        <h3>Sequential 1M Throughput (MiB/s)</h3>
        <table><thead><tr><th>Rank</th><th>Storage Target</th><th>Type</th><th>Read MiB/s</th><th>Write MiB/s</th><th>Total</th><th>Score</th></tr></thead>
        <tbody id="seqTable"></tbody></table>

        <h3>Mixed 70/30 4K IOPS (read + write)</h3>
        <table><thead><tr><th>Rank</th><th>Storage Target</th><th>Type</th><th>Read IOPS</th><th>Write IOPS</th><th>Total</th><th>Score</th></tr></thead>
        <tbody id="mixedTable"></tbody></table>
    </div>
</div>

<!-- Latency Ranking -->
<div class="card">
    <h2 class="collapsible open" onclick="toggleCollapse(this)">Latency Ranking</h2>
    <div class="collapse-content show">
        <p style="margin-bottom:12px;color:#666;font-size:0.9em">p99 latency from random-rw / 4k (lower is better, IOPS-adjusted scoring)</p>
        <table><thead><tr><th>Rank</th><th>Storage Target</th><th>Type</th><th>Avg p99 Read (ms)</th><th>Avg p99 Write (ms)</th><th>Combined (ms)</th><th>Score</th></tr></thead>
        <tbody id="latTable"></tbody></table>
    </div>
</div>

<div class="footer">Generated by vcf-storage-perf-tests</div>
</div>

<script>
RANKHTML_MID

    # Inject JSON data
    echo "const RANK_DATA = ${ranking_json};" >> "${html_file}"
    echo "const TARGET_INFO = ${target_info_json};" >> "${html_file}"

    # Inject environment metadata
    local env_json
    env_json="$(load_env_metadata)"
    if [[ -n "${env_json}" ]]; then
        echo "const ENV_META = ${env_json};" >> "${html_file}"
    else
        echo "const ENV_META = null;" >> "${html_file}"
    fi

    cat >> "${html_file}" <<'RANKHTML_JS'

function toggleCollapse(el) {
    el.classList.toggle('open');
    const content = el.nextElementSibling;
    content.classList.toggle('show');
}

// Render environment info
(function() {
    if (!ENV_META || !ENV_META.vcenter) return;
    const el = document.getElementById('envSection');
    const content = document.getElementById('envContent');
    el.style.display = 'block';
    const vc = ENV_META.vcenter;
    const hs = ENV_META.host_specs || {};
    const vm = ENV_META.test_vm || {};
    const vsanDs = (ENV_META.vsan_datastores || []).map(d => d.name + ' (' + d.capacity_gb + ' GB)').join(', ') || 'N/A';
    const nfsDs = (ENV_META.nfs_datastores || []).map(d => d.name + ' (' + d.capacity_gb + ' GB)').join(', ') || 'N/A';
    content.innerHTML = '<div style="display:grid;grid-template-columns:repeat(auto-fit,minmax(300px,1fr));gap:16px">' +
        '<div><h3 style="font-size:0.95em;color:#16213e;margin-bottom:8px">Infrastructure</h3>' +
        '<table class="info-table" style="font-size:0.85em"><tbody>' +
        '<tr><td style="font-weight:600;padding-right:12px">vCenter</td><td>' + (vc.name || '') + ' ' + (vc.version || '') + ' (build ' + (vc.build || '') + ')</td></tr>' +
        '<tr><td style="font-weight:600">Cluster</td><td>' + (ENV_META.cluster || '') + '</td></tr>' +
        '<tr><td style="font-weight:600">Hosts</td><td>' + (ENV_META.host_count || 0) + '</td></tr>' +
        '<tr><td style="font-weight:600">ESXi</td><td>' + (hs.esxi_version || '') + '</td></tr>' +
        '<tr><td style="font-weight:600">Server</td><td>' + (hs.vendor || '') + ' ' + (hs.model || '') + '</td></tr>' +
        '<tr><td style="font-weight:600">CPU</td><td>' + (hs.cpu_model || '') + ' (' + (hs.cpu_cores || 0) + 'C/' + (hs.cpu_threads || 0) + 'T)</td></tr>' +
        '<tr><td style="font-weight:600">RAM</td><td>' + (hs.ram_gb || 0) + ' GB</td></tr>' +
        '</tbody></table></div>' +
        '<div><h3 style="font-size:0.95em;color:#16213e;margin-bottom:8px">Storage</h3>' +
        '<table class="info-table" style="font-size:0.85em"><tbody>' +
        '<tr><td style="font-weight:600;padding-right:12px">vSAN</td><td>' + vsanDs + '</td></tr>' +
        '<tr><td style="font-weight:600">NFS</td><td>' + nfsDs + '</td></tr>' +
        '<tr><td style="font-weight:600">vSAN ESA</td><td>' + (ENV_META.is_esa ? 'Yes' : 'No') + '</td></tr>' +
        '</tbody></table></div>' +
        '<div><h3 style="font-size:0.95em;color:#16213e;margin-bottom:8px">Test VM</h3>' +
        '<table class="info-table" style="font-size:0.85em"><tbody>' +
        '<tr><td style="font-weight:600;padding-right:12px">Size</td><td>' + (vm.size || '') + ' (' + (vm.vcpu || 0) + ' vCPU, ' + (vm.memory_mb || 0) + ' MB)</td></tr>' +
        '<tr><td style="font-weight:600">fio runtime</td><td>' + (vm.fio_runtime || '') + '</td></tr>' +
        '<tr><td style="font-weight:600">fio iodepth</td><td>' + (vm.fio_iodepth || 0) + '</td></tr>' +
        '<tr><td style="font-weight:600">fio file size</td><td>' + (vm.fio_file_size || '') + '</td></tr>' +
        '</tbody></table></div></div>';
})();

function rankClass(i) { return i < 3 ? ['rank-1','rank-2','rank-3'][i] : ''; }

// Populate target info table
(function() {
    const el = document.getElementById('targetInfoSection');
    if (!TARGET_INFO.length) { el.innerHTML = '<p>No target info available.</p>'; return; }
    let html = '<table class="info-table"><tr><th>Storage Target</th><th>Type</th><th>Description</th><th>Configuration</th></tr>';
    TARGET_INFO.forEach(t => {
        html += `<tr><td>${t.target}</td><td>${t.type}</td><td>${t.description}</td><td>${t.detail}</td></tr>`;
    });
    html += '</table>';
    el.innerHTML = html;
})();

// Composite table + chart
(function() {
    const r = RANK_DATA.rankings;
    const body = document.getElementById('compositeBody');
    body.innerHTML = r.map((row, i) => `<tr class="${rankClass(i)}">
        <td>${i+1}</td><td>${row.target}</td><td>${row.classification}</td>
        <td>${(row.rand_score||0).toFixed(1)}</td><td>${(row.bw_score||0).toFixed(1)}</td>
        <td>${(row.mixed_score||0).toFixed(1)}</td><td>${(row.lat_score||0).toFixed(1)}</td>
        <td><strong>${(row.composite||0).toFixed(1)}</strong></td>
    </tr>`).join('');

    // Horizontal stacked bar
    new Chart(document.getElementById('compositeChart'), {
        type: 'bar',
        data: {
            labels: r.map(row => row.target),
            datasets: [
                { label: 'Random IOPS (40%)', data: r.map(row => +(row.rand_score * 0.4).toFixed(1)), backgroundColor: 'rgba(54,162,235,0.7)' },
                { label: 'Sequential BW (30%)', data: r.map(row => +(row.bw_score * 0.3).toFixed(1)), backgroundColor: 'rgba(75,192,192,0.7)' },
                { label: 'Mixed IOPS (20%)', data: r.map(row => +(row.mixed_score * 0.2).toFixed(1)), backgroundColor: 'rgba(255,159,64,0.7)' },
                { label: 'p99 Latency (10%)', data: r.map(row => +(row.lat_score * 0.1).toFixed(1)), backgroundColor: 'rgba(153,102,255,0.7)' }
            ]
        },
        options: {
            indexAxis: 'y', responsive: true,
            plugins: { title: { display: true, text: 'Weighted Score Breakdown' }, legend: { position: 'top' } },
            scales: { x: { beginAtZero: true, max: 110, stacked: true, title: { display: true, text: 'Weighted Score (best = 100)' } }, y: { stacked: true } }
        }
    });
})();

// Per-workload detail from raw data
(function() {
    const raw = RANK_DATA.raw;
    const rankings = RANK_DATA.rankings;

    // Helper: aggregate per target for a specific workload
    function workloadAgg(profile, bs, metric_read, metric_write, divisor) {
        const byTarget = {};
        raw.forEach(r => {
            if (r.fio_profile !== profile || r.block_size !== bs) return;
            const t = r.storage_target;
            if (!byTarget[t]) byTarget[t] = { reads: [], writes: [], type: r.storage_type };
            byTarget[t].reads.push((r[metric_read] || 0) / divisor);
            byTarget[t].writes.push((r[metric_write] || 0) / divisor);
        });
        const results = [];
        for (const [target, d] of Object.entries(byTarget)) {
            const avgR = d.reads.reduce((a,b) => a+b, 0) / d.reads.length;
            const avgW = d.writes.reduce((a,b) => a+b, 0) / d.writes.length;
            // Find score from rankings
            const rk = rankings.find(x => x.target === target);
            results.push({ target, type: d.type, read: avgR, write: avgW, total: avgR + avgW });
        }
        results.sort((a, b) => b.total - a.total);
        return results;
    }

    // Random 4K IOPS
    const randAgg = workloadAgg('random-rw.fio', '4k', 'read_iops', 'write_iops', 1);
    const randBody = document.getElementById('randTable');
    const randScoreMap = {};
    rankings.forEach(r => { randScoreMap[r.target] = r.rand_score || 0; });
    randBody.innerHTML = randAgg.map((a, i) => `<tr class="${rankClass(i)}">
        <td>${i+1}</td><td>${a.target}</td><td>${a.type}</td>
        <td>${a.read.toFixed(0)}</td><td>${a.write.toFixed(0)}</td><td>${a.total.toFixed(0)}</td>
        <td>${(randScoreMap[a.target]||0).toFixed(1)}</td>
    </tr>`).join('');

    // Sequential 1M BW (KiB/s → MiB/s)
    const seqAgg = workloadAgg('sequential-rw.fio', '1m', 'read_bw_kbs', 'write_bw_kbs', 1024);
    const seqBody = document.getElementById('seqTable');
    const seqScoreMap = {};
    rankings.forEach(r => { seqScoreMap[r.target] = r.bw_score || 0; });
    seqBody.innerHTML = seqAgg.map((a, i) => `<tr class="${rankClass(i)}">
        <td>${i+1}</td><td>${a.target}</td><td>${a.type}</td>
        <td>${a.read.toFixed(1)}</td><td>${a.write.toFixed(1)}</td><td>${a.total.toFixed(1)}</td>
        <td>${(seqScoreMap[a.target]||0).toFixed(1)}</td>
    </tr>`).join('');

    // Mixed 70/30 4K IOPS
    const mixedAgg = workloadAgg('mixed-70-30.fio', '4k', 'read_iops', 'write_iops', 1);
    const mixedBody = document.getElementById('mixedTable');
    const mixedScoreMap = {};
    rankings.forEach(r => { mixedScoreMap[r.target] = r.mixed_score || 0; });
    mixedBody.innerHTML = mixedAgg.map((a, i) => `<tr class="${rankClass(i)}">
        <td>${i+1}</td><td>${a.target}</td><td>${a.type}</td>
        <td>${a.read.toFixed(0)}</td><td>${a.write.toFixed(0)}</td><td>${a.total.toFixed(0)}</td>
        <td>${(mixedScoreMap[a.target]||0).toFixed(1)}</td>
    </tr>`).join('');

    // Latency table (random-rw / 4k, p99 in ns → ms)
    const latAgg = workloadAgg('random-rw.fio', '4k', 'read_lat_p99_ns', 'write_lat_p99_ns', 1e6);
    latAgg.sort((a, b) => a.total - b.total); // lower is better
    const latBody = document.getElementById('latTable');
    const latScoreMap = {};
    rankings.forEach(r => { latScoreMap[r.target] = r.lat_score || 0; });
    latBody.innerHTML = latAgg.map((a, i) => `<tr class="${rankClass(i)}">
        <td>${i+1}</td><td>${a.target}</td><td>${a.type}</td>
        <td>${a.read.toFixed(2)}</td><td>${a.write.toFixed(2)}</td><td>${(a.total/2).toFixed(2)}</td>
        <td>${(latScoreMap[a.target]||0).toFixed(1)}</td>
    </tr>`).join('');

    // Per-workload horizontal bar charts
    const chartDiv = document.getElementById('workloadCharts');
    function addWorkloadChart(label, agg, unit) {
        const card = document.createElement('div');
        card.className = 'card';
        card.innerHTML = `<h3>${label}</h3><canvas></canvas>`;
        chartDiv.appendChild(card);
        const canvas = card.querySelector('canvas');
        new Chart(canvas, {
            type: 'bar',
            data: {
                labels: agg.map(a => a.target),
                datasets: [
                    { label: 'Read', data: agg.map(a => +a.read.toFixed(2)), backgroundColor: 'rgba(54,162,235,0.7)' },
                    { label: 'Write', data: agg.map(a => +a.write.toFixed(2)), backgroundColor: 'rgba(255,99,132,0.7)' }
                ]
            },
            options: {
                indexAxis: 'y', responsive: true,
                plugins: { legend: { position: 'top' } },
                scales: { x: { beginAtZero: true, stacked: true, title: { display: true, text: unit } }, y: { stacked: true } }
            }
        });
    }
    addWorkloadChart('Random 4K IOPS', randAgg, 'IOPS');
    addWorkloadChart('Sequential 1M Throughput', seqAgg, 'MiB/s');
    addWorkloadChart('Mixed 70/30 4K IOPS', mixedAgg, 'IOPS');
})();
</script>
</body>
</html>
RANKHTML_JS

    log_info "Ranking HTML report generated: ${html_file}"
}

# ============================================================================
# Scale-Test HTML Report
# ============================================================================
# Inputs:
#   $1 ramp.csv          (vm_count,rate_iops,total_read_iops,total_write_iops,
#                         total_bw_mbs,avg_p50_ms,avg_p95_ms,max_p99_ms,sla_pass)
#   $2 ramp-summary.json (pool, latency_sla_ms, capacity_vms, ...)
#   $3 html_file         output path
# Produces a self-contained page with a dual-axis Chart.js plot (total IOPS
# vs write-p99 latency) and a per-step pass/fail table.
generate_scale_test_html_report() {
    local ramp_csv="$1"
    local ramp_summary="$2"
    local html_file="$3"

    if [[ ! -s "${ramp_csv}" ]]; then
        log_error "ramp.csv is empty or missing: ${ramp_csv}"
        return 1
    fi
    if [[ ! -s "${ramp_summary}" ]]; then
        log_error "ramp-summary.json is empty or missing: ${ramp_summary}"
        return 1
    fi
    if ! command -v python3 &>/dev/null; then
        log_error "python3 required for scale-test report generation"
        return 1
    fi

    local timestamp
    timestamp="$(date -u '+%Y-%m-%d %H:%M:%S UTC')"

    # Convert CSV + summary JSON to a single JS-ready blob.
    local data_json
    data_json="$(python3 -c "
import csv, json, sys
with open('${ramp_csv}') as f:
    reader = csv.DictReader(f)
    steps = []
    for row in reader:
        out = {}
        for k, v in row.items():
            if k == 'sla_pass':
                out[k] = (v == 'true')
                continue
            try:
                out[k] = int(v) if '.' not in v else float(v)
            except (ValueError, TypeError):
                out[k] = v
        steps.append(out)
with open('${ramp_summary}') as f:
    summary = json.load(f)
json.dump({'steps': steps, 'summary': summary}, sys.stdout, separators=(',', ':'))
" 2>/dev/null)" || {
        log_error "Failed to build scale-test JSON payload"
        return 1
    }

    local pool sla_ms cap_vms cap_iops cap_p99 breach_vms breach_p99 rate_iops resource_ceiling steps_count
    pool="$(jq -r '.pool' "${ramp_summary}")"
    sla_ms="$(jq -r '.latency_sla_ms' "${ramp_summary}")"
    cap_vms="$(jq -r '.capacity_vms' "${ramp_summary}")"
    cap_iops="$(jq -r '.total_iops_at_capacity' "${ramp_summary}")"
    cap_p99="$(jq -r '.p99_at_capacity_ms' "${ramp_summary}")"
    breach_vms="$(jq -r '.breach_vms' "${ramp_summary}")"
    breach_p99="$(jq -r '.p99_at_breach_ms' "${ramp_summary}")"
    rate_iops="$(jq -r '.rate_iops' "${ramp_summary}")"
    resource_ceiling="$(jq -r '.resource_ceiling' "${ramp_summary}")"
    steps_count="$(jq -r '.steps' "${ramp_summary}")"

    cat > "${html_file}" <<'SCALEHTML_TOP'
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width, initial-scale=1.0">
<title>VCF Storage Scale Test</title>
<script src="https://cdn.jsdelivr.net/npm/chart.js@4"></script>
<style>
*{box-sizing:border-box;margin:0;padding:0}
body{font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',Roboto,sans-serif;background:#f0f2f5;color:#333}
.header{background:linear-gradient(135deg,#1a1a2e 0%,#16213e 100%);color:#fff;padding:30px 40px}
.header h1{font-size:1.8em;font-weight:600}
.header .meta{font-size:0.9em;opacity:0.8;margin-top:8px}
.container{max-width:1400px;margin:0 auto;padding:20px}
.card{background:#fff;border-radius:8px;padding:20px;margin:20px 0;box-shadow:0 2px 4px rgba(0,0,0,0.08)}
.card h2{font-size:1.2em;color:#16213e;margin-bottom:12px}
.card h3{font-size:1em;color:#16213e;margin:16px 0 8px 0}
.summary-grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(200px,1fr));gap:16px;margin:10px 0}
.metric{background:#f8f9fa;border-left:4px solid #16213e;padding:12px 16px;border-radius:4px}
.metric .label{font-size:0.8em;color:#666;text-transform:uppercase;letter-spacing:0.5px}
.metric .value{font-size:1.6em;font-weight:600;color:#16213e;margin-top:4px}
.metric .unit{font-size:0.7em;color:#888;margin-left:4px}
.metric.ok{border-left-color:#43a047}
.metric.fail{border-left-color:#e53935}
table{border-collapse:collapse;width:100%;font-size:0.9em;margin:10px 0}
th,td{border:1px solid #e0e0e0;padding:8px 12px;text-align:right}
th{background:#16213e;color:#fff}
td:first-child,th:first-child{text-align:left}
tr.ok{background:#e8f5e9}
tr.fail{background:#ffebee}
tr.ok:hover{background:#c8e6c9}
tr.fail:hover{background:#ffcdd2}
.chart-container{margin:16px 0;height:420px;position:relative}
.method-list{margin:10px 0 10px 20px;line-height:1.7}
.method-list code{background:#f0f0f0;padding:2px 6px;border-radius:3px;font-size:0.9em}
.footer{text-align:center;padding:20px;font-size:0.8em;color:#999;margin-top:20px}
.badge{display:inline-block;padding:2px 8px;border-radius:10px;font-size:0.75em;background:#e0e0e0;color:#555;margin-left:4px}
.badge.warn{background:#fff3cd;color:#856404}
</style>
</head>
<body>
<div class="header">
    <h1>VCF Storage Scale Test</h1>
SCALEHTML_TOP

    local meta_line="Pool: <strong>${pool}</strong> &mdash; Generated: ${timestamp}"
    [[ -n "${RUN_ID:-}" ]] && meta_line+=" &mdash; Run: ${RUN_ID}"
    echo "    <div class=\"meta\">${meta_line}</div>" >> "${html_file}"

    cat >> "${html_file}" <<'SCALEHTML_MID'
</div>
<div class="container">

<!-- Summary -->
<div class="card">
    <h2>Capacity Summary</h2>
    <div class="summary-grid">
SCALEHTML_MID

    local ceiling_badge=""
    if [[ "${resource_ceiling}" == "true" ]]; then
        ceiling_badge=' <span class="badge warn">resource ceiling</span>'
    fi
    cat >> "${html_file}" <<HTMLBLK
        <div class="metric ok">
            <div class="label">Capacity (passing VMs)</div>
            <div class="value">${cap_vms}<span class="unit">VMs</span></div>
        </div>
        <div class="metric ok">
            <div class="label">Total IOPS @ Capacity</div>
            <div class="value">${cap_iops}</div>
        </div>
        <div class="metric ok">
            <div class="label">Write p99 @ Capacity</div>
            <div class="value">${cap_p99}<span class="unit">ms</span></div>
        </div>
        <div class="metric fail">
            <div class="label">SLA Breach At${ceiling_badge}</div>
            <div class="value">${breach_vms}<span class="unit">VMs</span></div>
        </div>
        <div class="metric fail">
            <div class="label">Write p99 @ Breach</div>
            <div class="value">${breach_p99}<span class="unit">ms</span></div>
        </div>
        <div class="metric">
            <div class="label">Per-VM Rate Cap</div>
            <div class="value">${rate_iops}<span class="unit">IOPS</span></div>
        </div>
        <div class="metric">
            <div class="label">SLA Threshold</div>
            <div class="value">&lt; ${sla_ms}<span class="unit">ms p99</span></div>
        </div>
        <div class="metric">
            <div class="label">Steps Executed</div>
            <div class="value">${steps_count}</div>
        </div>
HTMLBLK

    cat >> "${html_file}" <<'SCALEHTML_AFTER_SUMMARY'
    </div>
</div>

<!-- Ramp Chart -->
<div class="card">
    <h2>Aggregate IOPS &amp; Write-p99 Latency vs VM Count</h2>
    <div class="chart-container"><canvas id="rampChart"></canvas></div>
    <p style="font-size:0.85em;color:#666;margin-top:8px">
        Dashed red line marks the configured SLA. Where the latency curve crosses it
        is the capacity ceiling at the configured per-VM offered load.
    </p>
</div>

<!-- Per-step table -->
<div class="card">
    <h2>Ramp Steps</h2>
    <table id="stepsTable">
        <thead><tr>
            <th>VMs</th>
            <th>Total Read IOPS</th>
            <th>Total Write IOPS</th>
            <th>Total IOPS</th>
            <th>Total BW (MB/s)</th>
            <th>Avg p50 (ms)</th>
            <th>Avg p95 (ms)</th>
            <th>Max Write p99 (ms)</th>
            <th>SLA</th>
        </tr></thead>
        <tbody></tbody>
    </table>
</div>

<!-- Methodology -->
<div class="card">
    <h2>Methodology</h2>
    <p>This test progressively increases the VM count against a single storage target
    to find the density ceiling at a chosen per-VM offered load. Each VM runs an
    identical, rate-capped fio workload.</p>
    <h3>Phases</h3>
    <ul class="method-list">
        <li><strong>Phase 1 (doubling):</strong> 1 &rarr; 2 &rarr; 4 &rarr; 8 &rarr; ... VMs until write-p99 breaches the SLA.</li>
        <li><strong>Phase 2 (backfill):</strong> linear steps between the last passing and first failing count to pin the ceiling.</li>
    </ul>
    <h3>Per-step methodology fixes</h3>
    <ul class="method-list">
        <li><strong>Prefill:</strong> every VM sequentially writes the full test file before measurement, so the first-write allocation cost on thin-provisioned vSAN ESA / NFS VMDKs is not counted.</li>
        <li><strong>Sync barrier:</strong> all VMs in a step wait on a shared wall-clock epoch before starting fio, eliminating first-mover penalty where a single VM measures alone for tens of seconds.</li>
    </ul>
    <h3>Workload</h3>
    <ul class="method-list">
        <li><code>mixed-70-30-rated.fio</code> &mdash; 70/30 random read/write, 4k blocks, QD32, numjobs=1, rate-capped to keep offered load uniform across the ramp.</li>
    </ul>
</div>

<div class="footer">Generated by 06-generate-report.sh &mdash; VCF Storage Performance Tests</div>

<script>
SCALEHTML_AFTER_SUMMARY

    echo "const DATA = ${data_json};" >> "${html_file}"

    cat >> "${html_file}" <<'SCALEHTML_JS'
(function() {
    const steps = DATA.steps;
    const summary = DATA.summary;
    const sla = summary.latency_sla_ms;

    // Populate table — use textContent per cell rather than innerHTML so
    // any future non-numeric field can't smuggle markup into the page.
    const tbody = document.querySelector('#stepsTable tbody');
    const addCell = (tr, value, opts) => {
        const td = document.createElement('td');
        if (opts && opts.strong) {
            const b = document.createElement('strong');
            b.textContent = String(value);
            td.appendChild(b);
        } else {
            td.textContent = String(value);
        }
        tr.appendChild(td);
    };
    steps.forEach(s => {
        const tr = document.createElement('tr');
        tr.className = s.sla_pass ? 'ok' : 'fail';
        const total_iops = (s.total_read_iops || 0) + (s.total_write_iops || 0);
        addCell(tr, s.vm_count);
        addCell(tr, s.total_read_iops);
        addCell(tr, s.total_write_iops);
        addCell(tr, total_iops, { strong: true });
        addCell(tr, s.total_bw_mbs);
        addCell(tr, s.avg_p50_ms);
        addCell(tr, s.avg_p95_ms);
        addCell(tr, s.max_p99_ms);
        addCell(tr, s.sla_pass ? '✓ pass' : '✗ fail');
        tbody.appendChild(tr);
    });

    // Chart
    const labels = steps.map(s => s.vm_count);
    const iopsData = steps.map(s => (s.total_read_iops || 0) + (s.total_write_iops || 0));
    const p99Data = steps.map(s => s.max_p99_ms);
    const slaData = labels.map(() => sla);

    new Chart(document.getElementById('rampChart'), {
        type: 'line',
        data: {
            labels: labels,
            datasets: [
                {
                    label: 'Total IOPS',
                    data: iopsData,
                    borderColor: '#1976d2',
                    backgroundColor: 'rgba(25,118,210,0.1)',
                    yAxisID: 'y',
                    tension: 0.2,
                    fill: true,
                },
                {
                    label: 'Write p99 (ms)',
                    data: p99Data,
                    borderColor: '#e53935',
                    backgroundColor: 'rgba(229,57,53,0.1)',
                    yAxisID: 'y1',
                    tension: 0.2,
                },
                {
                    label: `SLA (${sla} ms)`,
                    data: slaData,
                    borderColor: '#e53935',
                    borderDash: [6, 4],
                    borderWidth: 1.5,
                    pointRadius: 0,
                    yAxisID: 'y1',
                }
            ]
        },
        options: {
            responsive: true,
            maintainAspectRatio: false,
            interaction: { mode: 'index', intersect: false },
            stacked: false,
            plugins: { legend: { position: 'top' } },
            scales: {
                x: { title: { display: true, text: 'VMs in step' } },
                y: {
                    type: 'linear', position: 'left',
                    title: { display: true, text: 'Total IOPS' },
                    beginAtZero: true,
                },
                y1: {
                    type: 'linear', position: 'right',
                    title: { display: true, text: 'Write p99 (ms)' },
                    grid: { drawOnChartArea: false },
                    beginAtZero: true,
                }
            }
        }
    });
})();
</script>
</body>
</html>
SCALEHTML_JS

    log_info "Scale-test HTML report generated: ${html_file}"
}
