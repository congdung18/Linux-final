#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
BACKUP_DIR="${REPO_ROOT}/backups"

cd "${REPO_ROOT}"

if [[ ! -f .env ]]; then
    echo "ERROR: .env not found in ${REPO_ROOT}" >&2
    exit 1
fi

set -a
# shellcheck source=/dev/null
source .env
set +a

BACKUP_FILE="${1:-$(ls -1t "${BACKUP_DIR}/${DB_NAME}_"*.sql.gz 2>/dev/null | head -n 1 || true)}"

if [[ -z "${BACKUP_FILE}" || ! -f "${BACKUP_FILE}" ]]; then
    echo "Usage: $0 [path/to/backup.sql.gz]" >&2
    echo "ERROR: No backup file found." >&2
    exit 1
fi

CHECKSUM_FILE="${BACKUP_FILE}.sha256"
if [[ ! -f "${CHECKSUM_FILE}" ]]; then
    echo "ERROR: Missing checksum file ${CHECKSUM_FILE}" >&2
    exit 1
fi

echo "[restore] Verifying SHA-256 checksum..."
(
    cd "$(dirname "${BACKUP_FILE}")"
    sha256sum -c "$(basename "${CHECKSUM_FILE}")"
)

echo "[restore] Restoring '${BACKUP_FILE}' into database '${DB_NAME}'..."
gunzip -c "${BACKUP_FILE}" | docker compose exec -T -e MYSQL_PWD="${DB_ROOT_PASS}" db \
    mariadb -u root "${DB_NAME}"

echo "[restore] Verifying row count in 'items':"
docker compose exec -T -e MYSQL_PWD="${DB_ROOT_PASS}" db \
    mariadb -u root "${DB_NAME}" -e "SELECT COUNT(*) AS total_items FROM items;"
