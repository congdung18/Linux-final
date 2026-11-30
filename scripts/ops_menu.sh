#!/usr/bin/env bash
# Điểm vào tương tác cho các tác vụ vận hành TV5 và backup/restore TV2.

set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck source=scripts/lib/ops_common.sh
source "${SCRIPT_DIR}/lib/ops_common.sh"

LOG_COMPONENT="ops-menu"
CONFIG_FILE="${OPS_CONFIG}"
MENU_INTERRUPTED=0

usage() {
    cat <<'EOF'
Sử dụng: ops_menu.sh [-c CONFIG] [-h | --help]

  -c CONFIG    Tệp ops.conf
  -h, --help   Hiển thị trợ giúp
EOF
}

if [[ "${1:-}" == "--help" ]]; then
    usage
    exit 0
fi

while getopts ":c:h" opt; do
    case "${opt}" in
        c) CONFIG_FILE="${OPTARG}" ;;
        h) usage; exit 0 ;;
        :) printf 'Tùy chọn -%s cần giá trị.\n' "${OPTARG}" >&2; exit 2 ;;
        \?) printf 'Tùy chọn không hợp lệ: -%s\n' "${OPTARG}" >&2; usage; exit 2 ;;
    esac
done
shift $((OPTIND - 1))
if (( $# != 0 )); then
    printf 'Không chấp nhận đối số: %s\n' "$*" >&2
    exit 2
fi

load_ops_config "${CONFIG_FILE}"
install_standard_traps

: "${BACKUP_MOUNT:=/mnt/data_backup}"
: "${MIN_BACKUP_FREE_MB:=512}"
: "${BACKUP_SCRIPT:=${SCRIPT_DIR}/backup.sh}"
: "${RESTORE_SCRIPT:=${SCRIPT_DIR}/restore.sh}"
require_uint MIN_BACKUP_FREE_MB "${MIN_BACKUP_FREE_MB}"

if (( EUID != 0 )); then
    log_error "Menu vận hành cần quyền root: sudo $0"
    exit 1
fi

# Ctrl+C chỉ hủy lần nhập hiện tại, không làm văng cả menu.
menu_interrupt() {
    MENU_INTERRUPTED=1
    printf '\nĐã hủy thao tác hiện tại; quay lại menu.\n'
}
trap menu_interrupt INT

pause_menu() {
    local _ignored
    printf '\nNhấn Enter để tiếp tục...'
    if ! IFS= read -r _ignored; then
        printf '\n'
    fi
}

service_state() {
    local service="$1"
    local state
    state="$(systemctl is-active "${service}" 2>/dev/null || true)"
    printf '%s' "${state:-not-found}"
}

show_summary() {
    local load memory disk
    load="$(awk '{print $1}' /proc/loadavg)"
    memory="$(free | awk '/^Mem:/ {printf "%.0f", 100*$3/$2}')"
    disk="$(df -P / | awk 'NR == 2 {print $5}')"
    printf '\n=== Linux Final Ops | %s ===\n' "$(date '+%F %T %Z')"
    printf 'Load: %-6s RAM: %-4s%% Disk /: %-5s App: %-10s DB: %s\n' \
        "${load}" "${memory}" "${disk}" "$(service_state myapp.service)" \
        "$(service_state mariadb.service)"
}

run_command() {
    if "$@"; then
        printf '\n[OK] Tác vụ hoàn tất.\n'
    else
        local rc=$?
        printf '\n[ERROR] Tác vụ thất bại (exit=%s). Xem %s.\n' "${rc}" "${OPS_LOG_FILE}" >&2
    fi
}

menu_deploy() {
    local source_dir target
    read -r -p 'Thư mục source: ' source_dir || return 0
    read -r -p 'Đích [web/app/all] (mặc định all): ' target || return 0
    target="${target:-all}"
    run_command "${SCRIPT_DIR}/deploy.sh" -s "${source_dir}" -t "${target}" -c "${CONFIG_FILE}"
}

menu_backup() {
    local available_mb
    if ! mountpoint -q -- "${BACKUP_MOUNT}"; then
        log_error "Phân vùng backup chưa mount: ${BACKUP_MOUNT}"
        return 0
    fi
    available_mb="$(df --output=avail -BM -- "${BACKUP_MOUNT}" | awk 'NR == 2 {gsub(/M/, "", $1); print $1}')"
    if (( available_mb < MIN_BACKUP_FREE_MB )); then
        log_error "Chỉ còn ${available_mb}MB; cần tối thiểu ${MIN_BACKUP_FREE_MB}MB trước backup."
        send_alert --force "[linux-final] Không đủ dung lượng backup" \
            "${BACKUP_MOUNT} chỉ còn ${available_mb}MB." || true
        return 0
    fi
    run_command "${BACKUP_SCRIPT}"
}

menu_restore() {
    local archive answer
    read -r -p 'Đường dẫn backup_*.tar.gz: ' archive || return 0
    read -r -p "Khôi phục từ '${archive}'? Gõ yes: " answer || return 0
    if [[ "${answer}" != "yes" ]]; then
        printf 'Đã hủy khôi phục.\n'
        return 0
    fi
    run_command "${RESTORE_SCRIPT}" -y "${archive}"
}

menu_health() {
    run_command "${SCRIPT_DIR}/health_check.sh" -f -c "${CONFIG_FILE}"
}

menu_rotate() {
    run_command "${SCRIPT_DIR}/log_rotate.sh" -c "${CONFIG_FILE}"
}

menu_alert() {
    if send_alert --force "[linux-final] Cảnh báo thử nghiệm" \
        "Cảnh báo mẫu từ $(hostname) lúc $(iso_timestamp)."; then
        printf '[OK] Kênh cảnh báo hoạt động.\n'
    else
        printf '[ERROR] Không gửi được cảnh báo; kiểm tra msmtp/mail/Telegram.\n' >&2
    fi
}

print_menu() {
    cat <<'EOF'
1) Triển khai & reload an toàn
2) Sao lưu hệ thống
3) Khôi phục dữ liệu
4) Health-check & cảnh báo
5) Xoay vòng & nén log
6) Gửi cảnh báo mẫu
0) Thoát
EOF
}

main() {
    local choice
    while true; do
        MENU_INTERRUPTED=0
        show_summary
        print_menu
        if ! read -r -p 'Chọn [0-6]: ' choice; then
            if (( MENU_INTERRUPTED == 1 )); then
                continue
            fi
            printf '\nHết dữ liệu nhập; thoát menu.\n'
            break
        fi

        case "${choice}" in
            1) menu_deploy; pause_menu ;;
            2) menu_backup; pause_menu ;;
            3) menu_restore; pause_menu ;;
            4) menu_health; pause_menu ;;
            5) menu_rotate; pause_menu ;;
            6) menu_alert; pause_menu ;;
            0) log_info "Người dùng thoát menu."; break ;;
            *) printf 'Lựa chọn không hợp lệ; chỉ nhập số 0..6.\n'; pause_menu ;;
        esac
    done
}

main

