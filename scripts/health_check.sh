#!/usr/bin/env bash
# Giám sát tài nguyên, dịch vụ, cổng và HTTP; gửi cảnh báo khi có sự cố.

set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck source=scripts/lib/ops_common.sh
source "${SCRIPT_DIR}/lib/ops_common.sh"

LOG_COMPONENT="health-check"
CONFIG_FILE="${OPS_CONFIG}"
QUIET=0
FORCE_ALERT=0
declare -a FAILURES=()

usage() {
    cat <<'EOF'
Sử dụng: health_check.sh [-q] [-f] [-c CONFIG] [-h | --help]

  -q          Chạy yên lặng (dành cho systemd timer)
  -f          Ép gửi cảnh báo, bỏ qua cooldown (dành cho demo)
  -c CONFIG   Tệp ops.conf (mặc định /etc/linux-final-ops/ops.conf)
  -h, --help  Hiển thị trợ giúp
EOF
}

if [[ "${1:-}" == "--help" ]]; then
    usage
    exit 0
fi

while getopts ":qfc:h" opt; do
    case "${opt}" in
        q) QUIET=1 ;;
        f) FORCE_ALERT=1 ;;
        c) CONFIG_FILE="${OPTARG}" ;;
        h) usage; exit 0 ;;
        :) printf 'Tùy chọn -%s cần giá trị.\n' "${OPTARG}" >&2; exit 2 ;;
        \?) printf 'Tùy chọn không hợp lệ: -%s\n' "${OPTARG}" >&2; usage; exit 2 ;;
    esac
done
shift $((OPTIND - 1))
if (( $# != 0 )); then
    printf 'Không chấp nhận đối số: %s\n' "$*" >&2
    usage
    exit 2
fi

load_ops_config "${CONFIG_FILE}"
LOG_QUIET="${QUIET}"
install_standard_traps

: "${CPU_THRESHOLD:=80}"
: "${MEM_THRESHOLD:=85}"
: "${DISK_THRESHOLD:=80}"
: "${MONITORED_SERVICES:=nginx|apache2 myapp.service mariadb|mysql fail2ban auditd ssh|sshd}"
: "${REQUIRED_PORTS:=80 443 127.0.0.1:3306 127.0.0.1:5000 2222}"
: "${DB_PORT:=3306}"
: "${HEALTH_URLS:=http://127.0.0.1/ https://127.0.0.1/}"
: "${HEALTH_URL_BACKEND:=http://127.0.0.1:5000/api/items}"
: "${CURL_TIMEOUT:=8}"
: "${BACKUP_MOUNT:=/mnt/data_backup}"

for threshold_name in CPU_THRESHOLD MEM_THRESHOLD DISK_THRESHOLD CURL_TIMEOUT DB_PORT; do
    require_uint "${threshold_name}" "${!threshold_name}"
done

# Gom lỗi thay vì dừng ở lỗi đầu tiên để cảnh báo có đầy đủ ngữ cảnh.
record_failure() {
    FAILURES+=("$*")
    log_error "$*"
}

# Lấy CPU từ hai mẫu /proc/stat; tránh phụ thuộc mpstat.
cpu_usage_percent() {
    local _cpu user nice system idle iowait irq softirq steal _guest _guest_nice
    local idle_first total_first idle_second total_second total_delta idle_delta

    read -r _cpu user nice system idle iowait irq softirq steal _guest _guest_nice < /proc/stat
    idle_first=$((idle + iowait))
    total_first=$((user + nice + system + idle + iowait + irq + softirq + steal))
    sleep 0.2
    read -r _cpu user nice system idle iowait irq softirq steal _guest _guest_nice < /proc/stat
    idle_second=$((idle + iowait))
    total_second=$((user + nice + system + idle + iowait + irq + softirq + steal))
    total_delta=$((total_second - total_first))
    idle_delta=$((idle_second - idle_first))
    if (( total_delta == 0 )); then
        printf '0\n'
    else
        printf '%s\n' "$((100 * (total_delta - idle_delta) / total_delta))"
    fi
}

# MemAvailable phản ánh cả cache có thể thu hồi, phù hợp hơn free thuần túy.
memory_usage_percent() {
    local total available
    total="$(awk '/^MemTotal:/ {print $2}' /proc/meminfo)"
    available="$(awk '/^MemAvailable:/ {print $2}' /proc/meminfo)"
    printf '%s\n' "$((100 * (total - available) / total))"
}

check_resources() {
    local cpu_used mem_used mount used
    cpu_used="$(cpu_usage_percent)"
    mem_used="$(memory_usage_percent)"
    log_info "CPU=${cpu_used}% RAM=${mem_used}%"

    (( cpu_used < CPU_THRESHOLD )) || record_failure "CPU ${cpu_used}% vượt ngưỡng ${CPU_THRESHOLD}%."
    (( mem_used < MEM_THRESHOLD )) || record_failure "RAM ${mem_used}% vượt ngưỡng ${MEM_THRESHOLD}%."

    for mount in / "${BACKUP_MOUNT}"; do
        if [[ "${mount}" != "/" ]] && ! mountpoint -q -- "${mount}"; then
            record_failure "Phân vùng sao lưu chưa mount: ${mount}."
            continue
        fi
        used="$(df -P -- "${mount}" | awk 'NR == 2 {gsub(/%/, "", $5); print $5}')"
        log_info "Disk mount=${mount} used=${used}%"
        (( used < DISK_THRESHOLD )) || record_failure "Disk ${mount} ${used}% vượt ngưỡng ${DISK_THRESHOLD}%."
    done
}

# Chọn tên unit đầu tiên tồn tại trong nhóm thay thế nginx|apache2.
resolve_service() {
    local alternatives="$1"
    local candidate
    local -a names
    IFS='|' read -r -a names <<< "${alternatives}"
    for candidate in "${names[@]}"; do
        if systemctl cat "${candidate}" >/dev/null 2>&1; then
            printf '%s\n' "${candidate}"
            return 0
        fi
    done
    return 1
}

check_services() {
    local group service
    for group in ${MONITORED_SERVICES}; do
        if ! service="$(resolve_service "${group}")"; then
            record_failure "Không tìm thấy unit nào trong nhóm ${group}."
            continue
        fi
        if systemctl is-active --quiet "${service}"; then
            log_info "Service ${service}=active"
        else
            record_failure "Dịch vụ ${service} không active (state=$(systemctl is-active "${service}" 2>/dev/null || true))."
        fi
    done
}

# Chuẩn hóa danh sách địa chỉ local từ ss để tái sử dụng cho mọi quy tắc cổng.
list_listeners() {
    ss -H -ltn | awk '{print $4}'
}

listener_matches_rule() {
    local rule="$1"
    local listener port
    if [[ "${rule}" == *:* ]]; then
        grep -Fqx -- "${rule}" <<< "${LISTENERS}" || \
            grep -Fqx -- "[${rule%:*}]:${rule##*:}" <<< "${LISTENERS}"
        return
    fi

    port="${rule}"
    while IFS= read -r listener; do
        if [[ "${listener##*:}" == "${port}" ]]; then
            return 0
        fi
    done <<< "${LISTENERS}"
    return 1
}

check_ports() {
    local rule
    LISTENERS="$(list_listeners)"
    for rule in ${REQUIRED_PORTS}; do
        if listener_matches_rule "${rule}"; then
            log_info "Port rule ${rule}=listening"
        else
            record_failure "Không có listener cho ${rule}."
        fi
    done

    if grep -Eq "^(0\.0\.0\.0|\*|\[::\]):${DB_PORT}$" <<< "${LISTENERS}"; then
        record_failure "CSDL đang lộ ra wildcard address trên cổng ${DB_PORT}."
    elif ! grep -Eq "^(127\.0\.0\.1|\[::1\]):${DB_PORT}$" <<< "${LISTENERS}"; then
        record_failure "CSDL không lắng nghe loopback trên cổng ${DB_PORT}."
    else
        log_info "Database bind=loopback-only port=${DB_PORT}"
    fi
}

check_http() {
    local url http_code
    for url in ${HEALTH_URLS} ${HEALTH_URL_BACKEND}; do
        if http_code="$(curl --fail --silent --show-error --insecure \
            --max-time "${CURL_TIMEOUT}" --output /dev/null --write-out '%{http_code}' -- "${url}")"; then
            log_info "HTTP url=${url} status=${http_code}"
        else
            record_failure "HTTP health-check thất bại: ${url}."
        fi
    done
}

main() {
    local alert_body
    log_info "Bắt đầu health-check host=$(hostname)."
    check_resources
    check_services
    check_ports
    check_http

    if (( ${#FAILURES[@]} > 0 )); then
        printf -v alert_body '%s\n' "${FAILURES[@]}"
        if (( FORCE_ALERT == 1 )); then
            send_alert --force "[linux-final] Health-check phát hiện ${#FAILURES[@]} lỗi" "${alert_body}" || true
        else
            send_alert "[linux-final] Health-check phát hiện ${#FAILURES[@]} lỗi" "${alert_body}" || true
        fi
        ALERT_SENT=1
        return 1
    fi

    log_info "Health-check đạt tất cả tiêu chí."
}

main

