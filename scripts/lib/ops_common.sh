#!/usr/bin/env bash
# Thư viện chung: cấu hình, log, cảnh báo và bẫy lỗi cho bộ công cụ TV5.

set -euo pipefail

DEFAULT_OPS_CONFIG="/etc/linux-final-ops/ops.conf"
OPS_CONFIG="${OPS_CONFIG:-${DEFAULT_OPS_CONFIG}}"
LOG_COMPONENT="${LOG_COMPONENT:-ops}"
LOG_QUIET="${LOG_QUIET:-0}"
ALERT_SENT="${ALERT_SENT:-0}"
ERROR_SEEN="${ERROR_SEEN:-0}"

# Giá trị an toàn giúp thư viện vẫn ghi được lỗi nếu tệp cấu hình hỏng.
OPS_LOG_DIR="${OPS_LOG_DIR:-/var/log/linux-final-ops}"
OPS_LOG_FILE="${OPS_LOG_FILE:-${OPS_LOG_DIR}/ops.log}"
ALERT_METHOD="${ALERT_METHOD:-auto}"
ALERT_EMAIL_FROM="${ALERT_EMAIL_FROM:-linux-final@localhost}"
ALERT_EMAIL_TO="${ALERT_EMAIL_TO:-root@localhost}"
ALERT_COOLDOWN_SECONDS="${ALERT_COOLDOWN_SECONDS:-300}"
ALERT_STATE_DIR="${ALERT_STATE_DIR:-/var/lib/linux-final-ops/alerts}"
TELEGRAM_BOT_TOKEN="${TELEGRAM_BOT_TOKEN:-}"
TELEGRAM_CHAT_ID="${TELEGRAM_CHAT_ID:-}"

# In hướng dẫn cài tệp cấu hình, sau đó dừng với mã lỗi rõ ràng.
config_error() {
    printf 'ERROR: %s\n' "$*" >&2
    return 1
}

# Nạp duy nhất tệp cấu hình trung tâm. Tham số thứ nhất có thể ghi đè đường dẫn.
load_ops_config() {
    local requested_config="${1:-${OPS_CONFIG}}"

    if [[ ! -r "${requested_config}" ]]; then
        config_error "Không đọc được cấu hình: ${requested_config}"
        config_error "Hãy sao chép configs/ops/ops.conf.example tới ${DEFAULT_OPS_CONFIG}."
        return 1
    fi

    OPS_CONFIG="${requested_config}"
    # shellcheck source=/dev/null
    source "${OPS_CONFIG}"

    : "${OPS_LOG_DIR:=/var/log/linux-final-ops}"
    : "${OPS_LOG_FILE:=${OPS_LOG_DIR}/ops.log}"
    : "${ALERT_METHOD:=auto}"
    : "${ALERT_EMAIL_FROM:=linux-final@localhost}"
    : "${ALERT_EMAIL_TO:=root@localhost}"
    : "${ALERT_COOLDOWN_SECONDS:=300}"
    : "${ALERT_STATE_DIR:=/var/lib/linux-final-ops/alerts}"
    : "${TELEGRAM_BOT_TOKEN:=}"
    : "${TELEGRAM_CHAT_ID:=}"
}

# Tạo timestamp ISO-8601 có múi giờ địa phương.
iso_timestamp() {
    date --iso-8601=seconds
}

# Ghi một dòng key=value dễ grep, đồng thời đẩy sự kiện vào journald/syslog.
write_log() {
    local level="$1"
    shift
    local message="$*"
    local timestamp line syslog_level

    timestamp="$(iso_timestamp)"
    message="${message//$'\n'/ }"
    line="timestamp=${timestamp} level=${level} component=${LOG_COMPONENT} pid=$$ message=\"${message}\""

    if mkdir -p -- "${OPS_LOG_DIR}" 2>/dev/null && touch -- "${OPS_LOG_FILE}" 2>/dev/null; then
        printf '%s\n' "${line}" >> "${OPS_LOG_FILE}"
    else
        printf '%s\n' "${line}" >&2
    fi

    case "${level}" in
        INFO) syslog_level="info" ;;
        WARNING) syslog_level="warning" ;;
        ERROR) syslog_level="err" ;;
        *) syslog_level="notice" ;;
    esac
    logger --tag "linux-final-${LOG_COMPONENT}" --priority "user.${syslog_level}" -- "${message}" 2>/dev/null || true
    if [[ "${LOG_QUIET}" != "1" ]]; then
        if [[ "${level}" == "ERROR" ]]; then
            printf '[%s] %s\n' "${level}" "${message}" >&2
        else
            printf '[%s] %s\n' "${level}" "${message}"
        fi
    fi
}

log_info() { write_log INFO "$*"; }
log_warn() { write_log WARNING "$*"; }
log_error() { write_log ERROR "$*"; }

# Kiểm tra số nguyên không âm dùng cho ngưỡng, retention và cooldown.
require_uint() {
    local name="$1"
    local value="$2"
    if [[ ! "${value}" =~ ^[0-9]+$ ]]; then
        log_error "${name} phải là số nguyên không âm (nhận '${value}')."
        return 2
    fi
}

# Gửi cảnh báo qua email và/hoặc Telegram. --force bỏ qua cooldown khi demo.
send_alert() {
    local force=0
    local subject body alert_key state_file now last_sent=0 delivered=0

    if [[ "${1:-}" == "--force" ]]; then
        force=1
        shift
    fi
    if (( $# < 2 )); then
        log_error "send_alert cần SUBJECT và MESSAGE."
        return 2
    fi

    subject="$1"
    shift
    body="$*"
    body="${body//\\n/$'\n'}"
    require_uint ALERT_COOLDOWN_SECONDS "${ALERT_COOLDOWN_SECONDS}" || return 2

    alert_key="$(printf '%s' "${subject}" | sha256sum | awk '{print $1}')"
    state_file="${ALERT_STATE_DIR}/${alert_key}.last"
    now="$(date +%s)"
    mkdir -p -- "${ALERT_STATE_DIR}" 2>/dev/null || true

    if [[ -r "${state_file}" ]]; then
        read -r last_sent < "${state_file}" || last_sent=0
    fi
    if [[ ! "${last_sent}" =~ ^[0-9]+$ ]]; then
        last_sent=0
    fi
    if (( force == 0 && now - last_sent < ALERT_COOLDOWN_SECONDS )); then
        log_warn "Bỏ qua cảnh báo đang cooldown: ${subject}"
        return 0
    fi

    case "${ALERT_METHOD}" in
        auto|msmtp)
            if command -v msmtp >/dev/null 2>&1; then
                if printf 'From: %s\nTo: %s\nSubject: %s\n\n%s\n' \
                    "${ALERT_EMAIL_FROM}" "${ALERT_EMAIL_TO}" "${subject}" "${body}" \
                    | msmtp -- "${ALERT_EMAIL_TO}"; then
                    delivered=1
                else
                    log_error "msmtp không gửi được cảnh báo '${subject}'."
                fi
            elif [[ "${ALERT_METHOD}" == "msmtp" ]]; then
                log_error "ALERT_METHOD=msmtp nhưng chưa cài msmtp."
            fi
            ;&
        mail)
            if (( delivered == 0 )) && command -v mail >/dev/null 2>&1; then
                if printf '%s\n' "${body}" | mail -s "${subject}" -- "${ALERT_EMAIL_TO}"; then
                    delivered=1
                else
                    log_error "mail không gửi được cảnh báo '${subject}'."
                fi
            elif [[ "${ALERT_METHOD}" == "mail" ]] && ! command -v mail >/dev/null 2>&1; then
                log_error "ALERT_METHOD=mail nhưng chưa cài mailutils."
            fi
            ;;
        none)
            ;;
        *)
            log_error "ALERT_METHOD không hợp lệ: ${ALERT_METHOD}"
            ;;
    esac

    if [[ -n "${TELEGRAM_BOT_TOKEN}" && -n "${TELEGRAM_CHAT_ID}" ]]; then
        if command -v curl >/dev/null 2>&1 && curl --fail --silent --show-error \
            --max-time 10 --request POST \
            --data-urlencode "chat_id=${TELEGRAM_CHAT_ID}" \
            --data-urlencode "text=${subject}"$'\n'"${body}" \
            "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/sendMessage" >/dev/null; then
            delivered=1
        else
            log_error "Telegram không gửi được cảnh báo '${subject}'."
        fi
    fi

    if (( delivered == 1 )); then
        printf '%s\n' "${now}" > "${state_file}" 2>/dev/null || true
        ALERT_SENT=1
        log_info "Đã gửi cảnh báo: ${subject}"
        return 0
    fi

    if [[ "${ALERT_METHOD}" == "none" && -z "${TELEGRAM_BOT_TOKEN}" ]]; then
        log_warn "Cảnh báo bị tắt bởi cấu hình: ${subject}"
    else
        log_error "Không có kênh nào gửi thành công cảnh báo: ${subject}"
    fi
    return 1
}

# ERR trap: ghi đủ mã thoát, dòng và câu lệnh; cố gửi cảnh báo nhưng không che lỗi gốc.
handle_error() {
    local exit_code="$1"
    local line_no="$2"
    local command_text="$3"

    trap - ERR
    ERROR_SEEN=1
    log_error "Lệnh lỗi: exit=${exit_code} line=${line_no} command=${command_text}"
    if (( ALERT_SENT == 0 )); then
        send_alert "[linux-final] ${LOG_COMPONENT} thất bại" \
            "Host: $(hostname -f 2>/dev/null || hostname)\nExit: ${exit_code}\nLine: ${line_no}\nCommand: ${command_text}" || true
    fi
    return "${exit_code}"
}

# EXIT trap: luôn ghi kết quả cuối, không thay đổi mã thoát của script.
handle_exit() {
    local exit_code="$1"
    if (( exit_code == 0 )); then
        log_info "Kết thúc thành công."
    elif (( ERROR_SEEN == 0 )); then
        log_error "Kết thúc với mã lỗi ${exit_code}."
    fi
}

# Cài trap thống nhất sau khi script đã nạp cấu hình và thiết lập component.
install_standard_traps() {
    trap 'handle_error $? "${LINENO}" "${BASH_COMMAND}"' ERR
    trap 'handle_exit $?' EXIT
}

