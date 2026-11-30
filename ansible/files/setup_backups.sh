#!/usr/bin/env bash
set -euo pipefail

# Configuration (overridable via environment or CLI flags)
WEB_HOST="${WEB_HOST:-10.0.1.10}"
WEB_USER="${WEB_USER:-azureuser}"
SSH_KEY="${SSH_KEY:-/root/.ssh/id_ed25519_backup}"
BACKUP_DIR="${BACKUP_DIR:-/var/backups/website}"
MANIFEST_NAME="${MANIFEST_NAME:-manifest.sha256}"
STAGING_DIR="${BACKUP_DIR}/.staging"
WEEKLY_DIR="${BACKUP_DIR}/weekly"

TIMESTAMP="$(date +%Y%m%d_%H%M%S)"
ARCHIVE_NAME="backup_${TIMESTAMP}.tar.gz"
ARCHIVE_PATH="${BACKUP_DIR}/${ARCHIVE_NAME}"
MANIFEST_PATH="${BACKUP_DIR}/${MANIFEST_NAME}"

mkdir -p "${BACKUP_DIR}" "${STAGING_DIR}/var/www/html" "${STAGING_DIR}/etc/nginx" "${WEEKLY_DIR}"

SSH_OPTS="-i ${SSH_KEY} -o BatchMode=yes -o StrictHostKeyChecking=accept-new"

# 1. Pull latest site content and NGINX configuration over private VNet
rsync -az --delete \
  --rsync-path="sudo rsync" \
  -e "ssh ${SSH_OPTS}" \
  "${WEB_USER}@${WEB_HOST}:/var/www/html/" \
  "${STAGING_DIR}/var/www/html/"

rsync -az --delete \
  --rsync-path="sudo rsync" \
  -e "ssh ${SSH_OPTS}" \
  "${WEB_USER}@${WEB_HOST}:/etc/nginx/" \
  "${STAGING_DIR}/etc/nginx/"

# 2. Package root-relative archive matching seed_backup.yml & restore.yml layout
tar -czf "${ARCHIVE_PATH}" -C "${STAGING_DIR}" var/www/html etc/nginx
chmod 0640 "${ARCHIVE_PATH}"

# 3. Record SHA-256 checksum in manifest.sha256 (two-space sha256sum format)
SHA256_SUM="$(sha256sum "${ARCHIVE_PATH}" | awk '{print $1}')"
echo "${SHA256_SUM}  ${ARCHIVE_NAME}" >> "${MANIFEST_PATH}"
chmod 0640 "${MANIFEST_PATH}"

# 4. Weekly snapshot promotion on Sundays (day of week == 7)
if [[ "$(date +%u)" -eq 7 ]]; then
  cp -p "${ARCHIVE_PATH}" "${WEEKLY_DIR}/${ARCHIVE_NAME}"
fi

# 5. Retention Pruning: 7-day daily archives & 4-week (28-day) weekly archives
find "${BACKUP_DIR}" -maxdepth 1 -type f -name 'backup_*.tar.gz' -mtime +7 -delete
find "${WEEKLY_DIR}" -maxdepth 1 -type f -name 'backup_*.tar.gz' -mtime +28 -delete

# 6. Rebuild manifest.sha256 so it only tracks retained daily archives
if [[ -f "${MANIFEST_PATH}" ]]; then
  TMP_MANIFEST="$(mktemp)"
  while IFS= read -r line; do
    entry_file="$(echo "${line}" | awk '{print $2}')"
    if [[ -n "${entry_file}" && -f "${BACKUP_DIR}/${entry_file}" ]]; then
      echo "${line}" >> "${TMP_MANIFEST}"
    fi
  done < "${MANIFEST_PATH}"
  mv "${TMP_MANIFEST}" "${MANIFEST_PATH}"
  chmod 0640 "${MANIFEST_PATH}"
fi

echo "BACKUP_OK ${ARCHIVE_NAME} ${SHA256_SUM}"
