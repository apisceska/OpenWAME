#!/bin/sh
set -e

DATA_DIR="/app/data"
BACKUP_OBJECT="backups/openwa-data.tar.gz"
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
  echo "[backup] Checking for existing backup in gs://$GCS_BACKUP_BUCKET/$BACKUP_OBJECT..."
  if curl -sf -H "Authorization: Bearer $TOKEN" \
    "https://storage.googleapis.com/storage/v1/b/${GCS_BACKUP_BUCKET}/o/backups%2Fopenwa-data.tar.gz?alt=media" \
    -o "$TMP_TAR"; then
    tar -xzf "$TMP_TAR" -C "$DATA_DIR"
    rm -f "$TMP_TAR"
    # Clean any stale Chromium lock files so Chrome always starts cleanly
    find "$DATA_DIR" -name "SingletonLock" -o -name "SingletonSocket" -o -name "SingletonCookie" | xargs rm -f 2>/dev/null || true
    echo "[backup] Restored /app/data successfully."
  else
    echo "[backup] No existing backup found. Starting fresh."
  fi
}

save_backup() {
  [ -z "$GCS_BACKUP_BUCKET" ] && return 0
  TOKEN=$(get_token) || return 0
  echo "[backup] Saving /app/data to gs://$GCS_BACKUP_BUCKET/$BACKUP_OBJECT..."
  tar --ignore-failed-read \
    --exclude='*/Cache' \
    --exclude='*/Code Cache' \
    --exclude='*/GPUCache' \
    --exclude='*/GrShaderCache' \
    --exclude='*/ShaderCache' \
    --exclude='*/Service Worker/CacheStorage' \
    --exclude='SingletonLock' \
    --exclude='SingletonSocket' \
    --exclude='SingletonCookie' \
    -czf "$TMP_TAR" -C "$DATA_DIR" . 2>/dev/null || true

  if [ -s "$TMP_TAR" ]; then
    curl -sf -X POST -H "Authorization: Bearer $TOKEN" \
      -H "Content-Type: application/gzip" \
      --data-binary @"$TMP_TAR" \
      "https://storage.googleapis.com/upload/storage/v1/b/${GCS_BACKUP_BUCKET}/o?uploadType=media&name=${BACKUP_OBJECT}" \
      > /dev/null && echo "[backup] Upload complete." || echo "[backup] Upload failed."
    rm -f "$TMP_TAR"
  fi
}

# 1. Restore before OpenWA boots
restore_backup

# 2. Periodic backup loop (first save after 5 mins, then every 30 mins)
(
  sleep 300
  while true; do
    save_backup
    sleep 1800
  done
) &
LOOP_PID=$!

# 3. Graceful shutdown: stop OpenWA, save final backup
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

# 4. Start OpenWA using the Dockerfile's original CMD
"$@" &
APP_PID=$!
wait "$APP_PID"
