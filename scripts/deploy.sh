#!/usr/bin/env bash
# Triển khai web/app có snapshot, kiểm tra trước reload, smoke test và auto-rollback.

set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck source=scripts/lib/ops_common.sh
source "${SCRIPT_DIR}/lib/ops_common.sh"

LOG_COMPONENT="deploy"
CONFIG_FILE="${OPS_CONFIG}"
SOURCE_DIR=""
TARGET="all"
SNAPSHOT_PATH=""
ACTIVE_WEB_SERVER=""

usage() {
    cat <<'EOF'
Sử dụng: deploy.sh -s SOURCE_DIR [-t web|app|all] [-c CONFIG] [-h | --help]

  -s SOURCE_DIR  Thư mục chứa mã/cấu hình phiên bản mới
  -t TARGET      web, app hoặc all (mặc định: all)
  -c CONFIG      Tệp ops.conf
  -h, --help     Hiển thị trợ giúp

Bố cục SOURCE_DIR được điều khiển bởi WEB_SOURCE_SUBDIR,
APP_SOURCE_SUBDIR và *_CONFIG_SOURCE_SUBDIR trong ops.conf.
EOF
}

if [[ "${1:-}" == "--help" ]]; then
    usage
    exit 0
fi

while getopts ":s:t:c:h" opt; do
    case "${opt}" in
        s) SOURCE_DIR="${OPTARG}" ;;
        t) TARGET="${OPTARG}" ;;
        c) CONFIG_FILE="${OPTARG}" ;;
        h) usage; exit 0 ;;
        :) printf 'Tùy chọn -%s cần giá trị.\n' "${OPTARG}" >&2; exit 2 ;;
        \?) printf 'Tùy chọn không hợp lệ: -%s\n' "${OPTARG}" >&2; usage; exit 2 ;;
    esac
done
shift $((OPTIND - 1))
if (( $# != 0 )) || [[ -z "${SOURCE_DIR}" ]]; then
    printf 'Bắt buộc dùng -s SOURCE_DIR và không có đối số thừa.\n' >&2
    usage
    exit 2
fi
if [[ "${TARGET}" != "web" && "${TARGET}" != "app" && "${TARGET}" != "all" ]]; then
    printf 'TARGET phải là web, app hoặc all.\n' >&2
    exit 2
fi

load_ops_config "${CONFIG_FILE}"
install_standard_traps

: "${WEB_SERVER:=auto}"
: "${WEB_ROOT:=/var/www/linux-final}"
: "${APP_DEPLOY_DIR:=/opt/myapp}"
: "${APP_SERVICE:=myapp.service}"
: "${APP_PORT:=5000}"
: "${DEPLOY_OWNER:=ubuntu}"
: "${DEPLOY_GROUP:=www-data}"
: "${WEB_SOURCE_SUBDIR:=web}"
: "${APP_SOURCE_SUBDIR:=configs/backend}"
: "${NGINX_CONFIG_SOURCE_SUBDIR:=configs/nginx}"
: "${APACHE_CONFIG_SOURCE_SUBDIR:=configs/apache2}"
: "${NGINX_CONFIG_DIR:=/etc/nginx/sites-available}"
: "${APACHE_CONFIG_DIR:=/etc/apache2/sites-available}"
: "${SNAPSHOT_DIR:=/var/backups/linux-final-ops}"
: "${SNAPSHOT_KEEP:=5}"
: "${DEPLOY_LOCK_FILE:=/run/lock/linux-final-deploy.lock}"
: "${HEALTH_URLS:=http://127.0.0.1/ https://127.0.0.1/}"
: "${HEALTH_URL_BACKEND:=http://127.0.0.1:5000/api/items}"
: "${CURL_TIMEOUT:=8}"
APP_UNIT_FILE="/etc/systemd/system/${APP_SERVICE}"

require_uint SNAPSHOT_KEEP "${SNAPSHOT_KEEP}"
require_uint APP_PORT "${APP_PORT}"
require_uint CURL_TIMEOUT "${CURL_TIMEOUT}"
if (( SNAPSHOT_KEEP == 0 )); then
    log_error "SNAPSHOT_KEEP phải lớn hơn 0."
    exit 2
fi
if (( EUID != 0 )); then
    log_error "Hãy chạy deploy bằng root: sudo $0 ..."
    exit 1
fi

SOURCE_DIR="$(realpath -- "${SOURCE_DIR}")"
if [[ ! -d "${SOURCE_DIR}" ]]; then
    log_error "Không tìm thấy SOURCE_DIR: ${SOURCE_DIR}"
    exit 1
fi

# Chặn đường dẫn cấu hình nguy hiểm trước mọi thao tác rm khi rollback.
assert_safe_target() {
    local path="$1"
    if [[ "${path}" != /* || "${path}" == "/" || "${path}" == "/etc" || "${path}" == "/var" ]]; then
        log_error "Đường dẫn đích không an toàn: ${path}"
        return 1
    fi
}

for configured_target in "${WEB_ROOT}" "${APP_DEPLOY_DIR}" "${NGINX_CONFIG_DIR}" \
    "${APACHE_CONFIG_DIR}" "${APP_UNIT_FILE}"; do
    assert_safe_target "${configured_target}"
done

resolve_web_server() {
    case "${WEB_SERVER}" in
        nginx|apache2)
            printf '%s\n' "${WEB_SERVER}"
            ;;
        auto)
            if command -v nginx >/dev/null 2>&1 || systemctl cat nginx >/dev/null 2>&1; then
                printf 'nginx\n'
            elif command -v apache2ctl >/dev/null 2>&1 || systemctl cat apache2 >/dev/null 2>&1; then
                printf 'apache2\n'
            else
                return 1
            fi
            ;;
        *)
            log_error "WEB_SERVER phải là auto, nginx hoặc apache2."
            return 2
            ;;
    esac
}

if [[ "${TARGET}" == "web" || "${TARGET}" == "all" ]]; then
    if ! ACTIVE_WEB_SERVER="$(resolve_web_server)"; then
        log_error "Không phát hiện được nginx/apache2."
        exit 1
    fi
fi

web_config_source() {
    if [[ "${ACTIVE_WEB_SERVER}" == "nginx" ]]; then
        printf '%s/%s\n' "${SOURCE_DIR}" "${NGINX_CONFIG_SOURCE_SUBDIR}"
    else
        printf '%s/%s\n' "${SOURCE_DIR}" "${APACHE_CONFIG_SOURCE_SUBDIR}"
    fi
}

web_config_target() {
    if [[ "${ACTIVE_WEB_SERVER}" == "nginx" ]]; then
        printf '%s\n' "${NGINX_CONFIG_DIR}"
    else
        printf '%s\n' "${APACHE_CONFIG_DIR}"
    fi
}

validate_source_layout() {
    local has_web=0
    if [[ "${TARGET}" == "web" || "${TARGET}" == "all" ]]; then
        [[ -d "${SOURCE_DIR}/${WEB_SOURCE_SUBDIR}" ]] && has_web=1
        [[ -d "$(web_config_source)" ]] && has_web=1
        if (( has_web == 0 )); then
            log_error "Không có ${WEB_SOURCE_SUBDIR} hoặc cấu hình ${ACTIVE_WEB_SERVER} trong source."
            return 1
        fi
    fi
    if [[ "${TARGET}" == "app" || "${TARGET}" == "all" ]]; then
        if [[ ! -d "${SOURCE_DIR}/${APP_SOURCE_SUBDIR}" ]]; then
            log_error "Thiếu source app: ${SOURCE_DIR}/${APP_SOURCE_SUBDIR}"
            return 1
        fi
        if [[ ! -f "${SOURCE_DIR}/${APP_SOURCE_SUBDIR}/app.py" ]]; then
            log_error "Source app không có app.py."
            return 1
        fi
    fi
}

# Lưu path vào tar theo basename để có thể phục hồi owner/mode chính xác.
snapshot_path() {
    local label="$1"
    local path="$2"
    if [[ -e "${path}" || -L "${path}" ]]; then
        tar --create --preserve-permissions --file "${SNAPSHOT_PATH}/${label}.tar" \
            --directory "$(dirname -- "${path}")" "$(basename -- "${path}")"
    else
        : > "${SNAPSHOT_PATH}/${label}.absent"
    fi
}

create_snapshot() {
    local timestamp
    timestamp="$(date '+%Y%m%dT%H%M%S')"
    SNAPSHOT_PATH="${SNAPSHOT_DIR}/${timestamp}-$$"
    mkdir -p -- "${SNAPSHOT_PATH}"
    if [[ "${TARGET}" == "web" || "${TARGET}" == "all" ]]; then
        snapshot_path web-root "${WEB_ROOT}"
        snapshot_path web-config "$(web_config_target)"
    fi
    if [[ "${TARGET}" == "app" || "${TARGET}" == "all" ]]; then
        snapshot_path app "${APP_DEPLOY_DIR}"
        snapshot_path app-unit "${APP_UNIT_FILE}"
    fi
    printf 'target=%s\nweb_server=%s\nsource=%s\ncreated=%s\n' \
        "${TARGET}" "${ACTIVE_WEB_SERVER:-none}" "${SOURCE_DIR}" "$(iso_timestamp)" \
        > "${SNAPSHOT_PATH}/metadata"
    log_info "Bước 1/5: snapshot=${SNAPSHOT_PATH}"
}

restore_path() {
    local label="$1"
    local path="$2"
    assert_safe_target "${path}" || return 1
    rm -rf -- "${path}"
    if [[ -f "${SNAPSHOT_PATH}/${label}.tar" ]]; then
        mkdir -p -- "$(dirname -- "${path}")"
        tar --extract --preserve-permissions --same-owner \
            --file "${SNAPSHOT_PATH}/${label}.tar" --directory "$(dirname -- "${path}")"
    fi
}

apply_permissions() {
    local path="$1"
    chown -R -- "${DEPLOY_OWNER}:${DEPLOY_GROUP}" "${path}"
    find "${path}" -type d -exec chmod 750 {} +
    find "${path}" -type f -exec chmod 640 {} +
    find "${path}" -type f \( -name '.env' -o -name '*.env' \) -exec chmod 600 {} +
}

sync_targets() {
    local web_source config_source config_target app_source
    if [[ "${TARGET}" == "web" || "${TARGET}" == "all" ]]; then
        web_source="${SOURCE_DIR}/${WEB_SOURCE_SUBDIR}"
        config_source="$(web_config_source)"
        config_target="$(web_config_target)"
        if [[ -d "${web_source}" ]]; then
            mkdir -p -- "${WEB_ROOT}" || return $?
            rsync --archive --delete -- "${web_source}/" "${WEB_ROOT}/" || return $?
            apply_permissions "${WEB_ROOT}" || return $?
        fi
        if [[ -d "${config_source}" ]]; then
            mkdir -p -- "${config_target}" || return $?
            rsync --archive --delete -- "${config_source}/" "${config_target}/" || return $?
            apply_permissions "${config_target}" || return $?
        fi
    fi

    if [[ "${TARGET}" == "app" || "${TARGET}" == "all" ]]; then
        app_source="${SOURCE_DIR}/${APP_SOURCE_SUBDIR}"
        mkdir -p -- "${APP_DEPLOY_DIR}" || return $?
        rsync --archive --delete --exclude='*.service' --exclude='*.env.example' -- \
            "${app_source}/" "${APP_DEPLOY_DIR}/" || return $?
        apply_permissions "${APP_DEPLOY_DIR}" || return $?
        if [[ -f "${app_source}/${APP_SERVICE}" ]]; then
            install -m 640 -o root -g root -- "${app_source}/${APP_SERVICE}" "${APP_UNIT_FILE}" || return $?
        fi
    fi
    log_info "Bước 2/5: đã đồng bộ và siết owner/mode."
}

validate_deployment() {
    if [[ "${TARGET}" == "web" || "${TARGET}" == "all" ]]; then
        if [[ "${ACTIVE_WEB_SERVER}" == "nginx" ]]; then
            nginx -t || return $?
        else
            apache2ctl configtest || return $?
        fi
    fi
    if [[ "${TARGET}" == "app" || "${TARGET}" == "all" ]]; then
        python3 -c 'import ast, pathlib, sys; p = pathlib.Path(sys.argv[1]); ast.parse(p.read_text(encoding="utf-8"), filename=str(p))' \
            "${APP_DEPLOY_DIR}/app.py" || return $?
        systemd-analyze verify "${APP_UNIT_FILE}" || return $?
    fi
    log_info "Bước 3/5: kiểm tra cú pháp đạt."
}

reload_services() {
    if [[ "${TARGET}" == "app" || "${TARGET}" == "all" ]]; then
        systemctl daemon-reload || return $?
        systemctl restart "${APP_SERVICE}" || return $?
    fi
    if [[ "${TARGET}" == "web" || "${TARGET}" == "all" ]]; then
        systemctl reload "${ACTIVE_WEB_SERVER}" || return $?
    fi
    log_info "Bước 4/5: đã reload/restart dịch vụ."
}

port_is_listening() {
    local port="$1"
    ss -H -ltn | awk '{print $4}' | grep -Eq ":${port}$"
}

smoke_test() {
    local url
    if [[ "${TARGET}" == "app" || "${TARGET}" == "all" ]]; then
        systemctl is-active --quiet "${APP_SERVICE}" || return $?
        port_is_listening "${APP_PORT}" || return $?
        curl --fail --silent --show-error --insecure --max-time "${CURL_TIMEOUT}" \
            --output /dev/null -- "${HEALTH_URL_BACKEND}" || return $?
    fi
    if [[ "${TARGET}" == "web" || "${TARGET}" == "all" ]]; then
        systemctl is-active --quiet "${ACTIVE_WEB_SERVER}" || return $?
        port_is_listening 80 || return $?
        port_is_listening 443 || return $?
        for url in ${HEALTH_URLS}; do
            curl --fail --silent --show-error --insecure --max-time "${CURL_TIMEOUT}" \
                --output /dev/null -- "${url}" || return $?
        done
    fi
    log_info "Bước 5/5: post-deploy smoke test đạt."
}

rollback() {
    local reason="$1"
    local rollback_failed=0
    log_error "Triển khai lỗi (${reason}); bắt đầu auto-rollback từ ${SNAPSHOT_PATH}."

    if [[ "${TARGET}" == "web" || "${TARGET}" == "all" ]]; then
        restore_path web-root "${WEB_ROOT}" || rollback_failed=1
        restore_path web-config "$(web_config_target)" || rollback_failed=1
    fi
    if [[ "${TARGET}" == "app" || "${TARGET}" == "all" ]]; then
        restore_path app "${APP_DEPLOY_DIR}" || rollback_failed=1
        restore_path app-unit "${APP_UNIT_FILE}" || rollback_failed=1
        systemctl daemon-reload || rollback_failed=1
        systemctl restart "${APP_SERVICE}" || rollback_failed=1
    fi
    if [[ "${TARGET}" == "web" || "${TARGET}" == "all" ]]; then
        if [[ "${ACTIVE_WEB_SERVER}" == "nginx" ]]; then
            nginx -t || rollback_failed=1
        else
            apache2ctl configtest || rollback_failed=1
        fi
        systemctl reload "${ACTIVE_WEB_SERVER}" || rollback_failed=1
    fi
    smoke_test || rollback_failed=1

    if (( rollback_failed == 0 )); then
        log_info "Rollback hoàn tất; dịch vụ đã được phục hồi."
    else
        log_error "Rollback có lỗi; cần can thiệp thủ công ngay."
    fi
    send_alert --force "[linux-final] Deploy lỗi, đã chạy rollback" \
        "Host: $(hostname)\nLý do: ${reason}\nSnapshot: ${SNAPSHOT_PATH}\nRollback failed: ${rollback_failed}" || true
    ALERT_SENT=1
    return "${rollback_failed}"
}

run_stage_or_rollback() {
    local stage_name="$1"
    shift
    local stage_rc=0
    ( set -e; "$@" ) || stage_rc=$?
    if (( stage_rc != 0 )); then
        rollback "${stage_name}, exit=${stage_rc}" || true
        return "${stage_rc}"
    fi
}

prune_snapshots() {
    local -a snapshots
    local index
    mapfile -t snapshots < <(
        find "${SNAPSHOT_DIR}" -mindepth 1 -maxdepth 1 -type d \
            -name '????????T??????-*' -printf '%f\n' | sort -r
    )
    for ((index = SNAPSHOT_KEEP; index < ${#snapshots[@]}; index += 1)); do
        rm -rf -- "${SNAPSHOT_DIR:?}/${snapshots[index]}"
        log_info "Đã xóa snapshot cũ: ${snapshots[index]}"
    done
}

main() {
    validate_source_layout
    mkdir -p -- "$(dirname -- "${DEPLOY_LOCK_FILE}")"
    exec 9> "${DEPLOY_LOCK_FILE}"
    if ! flock -n 9; then
        log_error "Một tiến trình deploy khác đang chạy."
        return 1
    fi

    create_snapshot
    run_stage_or_rollback "đồng bộ file" sync_targets
    run_stage_or_rollback "kiểm tra cấu hình" validate_deployment
    run_stage_or_rollback "reload dịch vụ" reload_services
    run_stage_or_rollback "smoke test" smoke_test
    prune_snapshots
    log_info "Triển khai ${TARGET} thành công từ ${SOURCE_DIR}."
}

main

