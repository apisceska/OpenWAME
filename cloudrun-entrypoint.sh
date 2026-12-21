#!/bin/sh
set -e

DATA_DIR="/app/data"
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
  if TOKEN="$TOKEN" TMP_TAR="$TMP_TAR" node -e '
    const https = require("https");
    const fs = require("fs");
    const url = `https://storage.googleapis.com/storage/v1/b/${process.env.GCS_BACKUP_BUCKET}/o/backups%2Fopenwa-data.tar.gz?alt=media`;
    const req = https.get(url, { headers: { Authorization: "Bearer " + process.env.TOKEN } }, (res) => {
      if (res.statusCode >= 200 && res.statusCode < 300) {
        const out = fs.createWriteStream(process.env.TMP_TAR);
        res.pipe(out);
        out.on("finish", () => out.close(() => process.exit(0)));
      } else {
        res.resume();
        process.exit(1);
      }
    });
    req.on("error", (err) => { console.error("[backup] Restore error:", err.message); process.exit(1); });
  '; then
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
    --exclude='./media' \
    --exclude='*/media' \
    --exclude='./uploads' \
    --exclude='*/Cache' \
    --exclude='*/Cache_Data' \
    --exclude='*/Media Cache' \
    --exclude='*/Code Cache' \
    --exclude='*/GPUCache' \
    --exclude='*/GrShaderCache' \
    --exclude='*/ShaderCache' \
    --exclude='*/DawnCache' \
    --exclude='*/DawnGraphiteCache' \
    --exclude='*/DawnWebGPUCache' \
    --exclude='*/Crashpad' \
    --exclude='*/Service Worker/CacheStorage' \
    --exclude='*/Service Worker/ScriptCache' \
    --exclude='*/blob_storage' \
    --exclude='*/Safe Browsing*' \
    --exclude='*/OptimizationGuide*' \
    --exclude='*/BrowserMetrics*' \
    --exclude='SingletonLock' \
    --exclude='SingletonSocket' \
    --exclude='SingletonCookie' \
    -czf "$TMP_TAR" -C "$DATA_DIR" . 2>/dev/null || true

  if [ -s "$TMP_TAR" ]; then
    TOKEN="$TOKEN" TMP_TAR="$TMP_TAR" node -e '
      const https = require("https");
      const fs = require("fs");
      const stat = fs.statSync(process.env.TMP_TAR);
      const url = `https://storage.googleapis.com/upload/storage/v1/b/${process.env.GCS_BACKUP_BUCKET}/o?uploadType=media&name=backups%2Fopenwa-data.tar.gz`;
      const req = https.request(url, {
        method: "POST",
        headers: {
          Authorization: "Bearer " + process.env.TOKEN,
          "Content-Type": "application/gzip",
          "Content-Length": stat.size
        }
      }, (res) => {
        let body = "";
        res.on("data", (c) => { if (body.length < 300) body += c; });
        res.on("end", () => {
          if (res.statusCode >= 200 && res.statusCode < 300) {
            console.log(`[backup] Upload complete (${(stat.size / 1048576).toFixed(1)} MB, HTTP ${res.statusCode}).`);
            process.exit(0);
          } else {
            console.error(`[backup] Upload failed (HTTP ${res.statusCode}): ${body}`);
            process.exit(1);
          }
        });
      });
      req.on("error", (err) => { console.error("[backup] Upload error:", err.message); process.exit(1); });
      fs.createReadStream(process.env.TMP_TAR).pipe(req);
    ' || true
    rm -f "$TMP_TAR"
  fi
}

restore_backup

(
  sleep 120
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
