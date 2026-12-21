#!/bin/sh
set -e

DATA_DIR="/app/data"
BACKUP_OBJECT_ENCODED="backups%2Fopenwa-data.tar.gz"
TMP_TAR="/tmp/openwa-data.tar.gz"

mkdir -p "$DATA_DIR"

get_token() {
  curl -sf -H "Metadata-Flavor: Google" \
    "http://metadata.google.internal/computeMetadata/v1/instance/service-accounts/default/token" \
    | node -e "const d = JSON.parse(require('fs').readFileSync(0,'utf8')); process.stdout.write(d.access_token || '');"
}

restore_backup() {
  [ -z "$GCS_BACKUP_BUCKET" ] && return 0
  TOKEN=$(get_token) || return 0
  echo "[backup] Checking for existing backup in gs://$GCS_BACKUP_BUCKET/backups/openwa-data.tar.gz..."
  if curl -sf -H "Authorization: Bearer $TOKEN" \
    "https://storage.googleapis.com/storage/v1/b/${GCS_BACKUP_BUCKET}/o/${BACKUP_OBJECT_ENCODED}?alt=media" \
    -o "$TMP_TAR"; then
    tar -xzf "$TMP_TAR" -C "$DATA_DIR"
    rm -f "$TMP_TAR"
    find "$DATA_DIR" -name "SingletonLock" -o -name "SingletonSocket" -o -name "SingletonCookie" | xargs rm -f 2>/dev/null || true
    echo "[backup] Restored /app/data successfully."
  else
    echo "[backup] No existing backup found. Starting fresh."
  fi
}

save_backup() {
  [ -z "$GCS_BACKUP_BUCKET" ] && return 0
  TOKEN=$(get_token) || return 0
  echo "[backup] Saving /app/data to gs://$GCS_BACKUP_BUCKET/backups/openwa-data.tar.gz..."
  tar --ignore-failed-read \
    --exclude='*/Cache' \
    --exclude='*/Code Cache' \
    --exclude='*/GPUCache' \
    --exclude='*/GrShaderCache' \
    --exclude='*/ShaderCache' \
    --exclude='*/DawnCache' \
    --exclude='*/Crashpad' \
    --exclude='*/Service Worker/CacheStorage' \
    --exclude='SingletonLock' \
    --exclude='SingletonSocket' \
    --exclude='SingletonCookie' \
    -czf "$TMP_TAR" -C "$DATA_DIR" . 2>/dev/null || true

  if [ -s "$TMP_TAR" ]; then
    SIZE=$(du -h "$TMP_TAR" | cut -f1)
    HTTP_CODE=$(curl -sS -o /tmp/gcs-resp.txt -w "%{http_code}" -X POST \
      -H "Authorization: Bearer $TOKEN" \
      -H "Content-Type: application/gzip" \
      -H "Expect:" \
      -T "$TMP_TAR" \
      "https://storage.googleapis.com/upload/storage/v1/b/${GCS_BACKUP_BUCKET}/o?uploadType=media&name=${BACKUP_OBJECT_ENCODED}") || true
    case "$HTTP_CODE" in
      2[0-9][0-9]) echo "[backup] Upload complete ($SIZE, HTTP $HTTP_CODE)." ;;
      *) echo "[backup] Upload failed ($SIZE, HTTP ${HTTP_CODE:-000}): $(head -c 300 /tmp/gcs-resp.txt 2>/dev/null)" ;;
    esac
    rm -f "$TMP_TAR" /tmp/gcs-resp.txt
  fi
}

restore_backup

(
  sleep 300
  while true; do
    save_backup
    sleep 1800
  done
) &
LOOP_PID=$!

cleanup() {
  echo "[backup] Shutdown signal received. Stopping OpenWA and saving final backup..."
  kill "$LOOP_PID" 2>/dev/null || true
  if [ -n "$APP_PID" ]; then
    kill -TERM "$APP_PID" 2>/dev/null || true
    wait "$APP_PID" 2>/dev/null || true
  fi
  save_backup
  exit 0
}
trap cleanup TERM INT

"$@" &
APP_PID=$!
wait "$APP_PID"
