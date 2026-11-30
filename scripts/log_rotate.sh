#!/usr/bin/env bash
# Xoay log theo copytruncate, nén gzip và giữ đúng N thế hệ.

set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck source=scripts/lib/ops_common.sh
source "${SCRIPT_DIR}/lib/ops_common.sh"

LOG_COMPONENT="log-rotate"
CONFIG_FILE="${OPS_CONFIG}"
LOG_FILE=""
KEEP=""
MIN_SIZE_KB=""

usage() {
    cat <<'EOF'
Sử dụng: log_rotate.sh [-f LOG_FILE] [-k SỐ_BẢN] [-m KB] [-c CONFIG] [-h | --help]

  -f LOG_FILE  File log cần xoay (mặc định OPS_LOG_FILE)
  -k SỐ_BẢN   Số thế hệ .gz giữ lại
  -m KB        Chỉ xoay khi file đạt ít nhất số KB này
  -c CONFIG    Tệp ops.conf
  -h, --help   Hiển thị trợ giúp
EOF
}

if [[ "${1:-}" == "--help" ]]; then
    usage
    exit 0
fi

while getopts ":f:k:m:c:h" opt; do
    case "${opt}" in
        f) LOG_FILE="${OPTARG}" ;;
        k) KEEP="${OPTARG}" ;;
        m) MIN_SIZE_KB="${OPTARG}" ;;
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

LOG_FILE="${LOG_FILE:-${OPS_LOG_FILE}}"
KEEP="${KEEP:-${LOG_KEEP_GENERATIONS:-7}}"
MIN_SIZE_KB="${MIN_SIZE_KB:-${LOG_MIN_SIZE_KB:-1}}"
: "${LOG_ROTATE_LOCK_FILE:=/run/lock/linux-final-logrotate.lock}"

require_uint KEEP "${KEEP}"
require_uint MIN_SIZE_KB "${MIN_SIZE_KB}"
if (( KEEP == 0 )); then
    log_error "KEEP phải lớn hơn 0."
    exit 2
fi
if [[ ! -f "${LOG_FILE}" || -L "${LOG_FILE}" ]]; then
    log_error "LOG_FILE phải là file thường, không phải symlink: ${LOG_FILE}"
    exit 1
fi

mkdir -p -- "$(dirname -- "${LOG_ROTATE_LOCK_FILE}")"
exec 9> "${LOG_ROTATE_LOCK_FILE}"
if ! flock -n 9; then
    log_error "Một tiến trình log_rotate khác đang chạy."
    exit 1
fi

size_bytes="$(stat --format='%s' -- "${LOG_FILE}")"
min_bytes=$((MIN_SIZE_KB * 1024))
if (( size_bytes < min_bytes )); then
    log_info "Bỏ qua ${LOG_FILE}: ${size_bytes} byte < ${min_bytes} byte."
    exit 0
fi

timestamp="$(date '+%Y%m%dT%H%M%S%N')"
rotated="${LOG_FILE}.${timestamp}"
temporary="${rotated}.tmp"

# Nén bản sao hoàn chỉnh trước rồi mới truncate file gốc để không để lại bản dở.
cp --preserve=mode,ownership,timestamps -- "${LOG_FILE}" "${temporary}"
gzip -9 -- "${temporary}"
mv -- "${temporary}.gz" "${rotated}.gz"
: > "${LOG_FILE}"
log_info "Đã xoay ${LOG_FILE} -> ${rotated}.gz (${size_bytes} byte)."

# find -printf sắp theo timestamp trong tên; xóa mọi bản ngoài N bản mới nhất.
mapfile -t generations < <(
    find "$(dirname -- "${LOG_FILE}")" -maxdepth 1 -type f \
        -name "$(basename -- "${LOG_FILE}").*.gz" -printf '%f\n' | sort -r
)
for ((index = KEEP; index < ${#generations[@]}; index += 1)); do
    old_file="$(dirname -- "${LOG_FILE}")/${generations[index]}"
    rm -- "${old_file}"
    log_info "Đã xóa thế hệ cũ: ${old_file}"
done

