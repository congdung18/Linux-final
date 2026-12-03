#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
BACKUP_DIR="${REPO_ROOT}/backups"
LOCK_FILE="/tmp/linux-final-docker-backup.lock"
RETENTION_COUNT=7

cd "${REPO_ROOT}"

if [[ ! -f .env ]]; then
    echo "ERROR: .env not found in ${REPO_ROOT}" >&2
    exit 1
fi

set -a
# shellcheck source=/dev/null
source .env
set +a

mkdir -p "${BACKUP_DIR}"

exec 9>"${LOCK_FILE}"
if ! flock -n 9; then
    echo "ERROR: Another backup is already running." >&2
    exit 1
fi

TIMESTAMP="$(date +%Y%m%d_%H%M%S)"
BACKUP_FILE="${BACKUP_DIR}/${DB_NAME}_${TIMESTAMP}.sql.gz"

echo "[backup] Dumping database '${DB_NAME}' from container 'db'..."
docker compose exec -T -e MYSQL_PWD="${DB_ROOT_PASS}" db \
    mariadb-dump --single-transaction --routines --triggers -u root "${DB_NAME}" \
    | gzip > "${BACKUP_FILE}"

(
    cd "${BACKUP_DIR}"
    sha256sum "$(basename "${BACKUP_FILE}")" > "$(basename "${BACKUP_FILE}").sha256"
)

echo "[backup] Created: ${BACKUP_FILE}"
echo "[backup] Checksum: ${BACKUP_FILE}.sha256"

# Retention: keep only the newest RETENTION_COUNT dumps
mapfile -t OLD_BACKUPS < <(ls -1t "${BACKUP_DIR}/${DB_NAME}_"*.sql.gz 2>/dev/null | tail -n +$((RETENTION_COUNT + 1)))
for old in "${OLD_BACKUPS[@]}"; do
    rm -f "${old}" "${old}.sha256"
    echo "[backup] Pruned old backup: ${old}"
done
