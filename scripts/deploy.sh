
#!/usr/bin/env bash
# PyMonitor Tech 3.0 - Unikraft Cloud deployment
# Usage: bash scripts/deploy.sh prepare|build|deploy

set -Eeuo pipefail

CLI="unikraft"
PHASE="${1:?Usage: deploy.sh <prepare|build|deploy>}"

ROOT_DIR="$(pwd)"
BUILD_DIR="$ROOT_DIR/_build"
ROOTFS="$BUILD_DIR/rootfs"

NAME="$(printf '%s' "${PROJECT_NAME:-${GITHUB_REPOSITORY##*/}}" \
  | tr '[:upper:]' '[:lower:]' \
  | sed -e 's/[^a-z0-9-]/-/g' -e 's/^-*//' -e 's/-*$//')"

REGIONS="$(printf '%s' "${REGIONS:-sin}" | tr ',' ' ' | sed 's/ - .*//')"
MEMORY_MB="${MEMORY_MB:-1024}"
APP_PORT="${APP_PORT:-3000}"
VOLUME_MB="${VOLUME_MB:-1024}"

if [[ -z "$NAME" ]]; then
  echo "ERROR: project name is empty"
  exit 1
fi

login() {
  local token
  token="${UNIKRAFT_API_TOKEN:?Missing UNIKRAFT_API_TOKEN}"

  local org
  org="$(printf '%s' "$token" | base64 -d | cut -d: -f1 \
    | sed -e 's/^robot\$//' -e 's/\.users\.kraftcloud$//')"

  if [[ -z "$org" ]]; then
    echo "ERROR: cannot determine Unikraft organization from token"
    exit 1
  fi

  printf '%s' "$token" | "$CLI" login \
    --token=- \
    --organization "$org" >/dev/null

  ORG="$org"
  echo "Logged in to Unikraft organization: $ORG"
}

case "$PHASE" in

prepare)
  echo "========== PREPARE P YMONITOR =========="

  for f in app.py main.py requirements.txt; do
    [[ -f "$f" ]] || {
      echo "ERROR: missing project file: $f"
      exit 1
    }
  done

  [[ -d templates ]] || {
    echo "ERROR: templates directory is missing"
    exit 1
  }

  [[ -d static ]] || {
    echo "ERROR: static directory is missing"
    exit 1
  }

  [[ -f scripts/pull-base.py ]] || {
    echo "ERROR: scripts/pull-base.py is missing"
    exit 1
  }

  rm -rf "$BUILD_DIR"
  mkdir -p "$ROOTFS/opt/pymonitor"
  mkdir -p "$ROOTFS/app"

  echo "Downloading Python 3.12 Alpine base image..."

  python3 scripts/pull-base.py \
    library/python 3.12-alpine "$ROOTFS" || \
  python3 scripts/pull-base.py \
    library/python 3.12-alpine "$ROOTFS" \
    https://mirror.gcr.io

  echo "Copying PyMonitor application files..."

  cp app.py main.py requirements.txt "$ROOTFS/opt/pymonitor/"
  cp -a templates "$ROOTFS/opt/pymonitor/"
  cp -a static "$ROOTFS/opt/pymonitor/"

  echo "Installing Python dependencies for Alpine Linux..."

  python3 -m pip install \
    --disable-pip-version-check \
    --no-compile \
    --only-binary=:all: \
    --platform musllinux_1_2_x86_64 \
    --python-version 3.12 \
    --implementation cp \
    --abi cp312 \
    --target "$ROOTFS/opt/pymonitor/pylibs" \
    -r requirements.txt

  cat > "$ROOTFS/opt/pymonitor/start.sh" <<'START'
#!/bin/sh
set -eu

export PORT="${PORT:-3000}"
export DATA_DIR="${DATA_DIR:-/app}"
export DB_PATH="${DB_PATH:-/app/pymonitor.db}"
export PYTHONPATH="/opt/pymonitor/pylibs:/opt/pymonitor"

mkdir -p /app
cd /opt/pymonitor

echo "Starting PyMonitor Tech 3.0"
echo "Listen port: ${PORT}"
echo "Database: ${DB_PATH}"

exec /usr/local/bin/python3 -m gunicorn \
  --workers 1 \
  --threads 8 \
  --timeout 120 \
  --bind "0.0.0.0:${PORT}" \
  app:app
START

  chmod 755 "$ROOTFS/opt/pymonitor/start.sh"

  cat > "$BUILD_DIR/Kraftfile" <<'KRAFT'
spec: v0.7
runtime: base-compat:latest
rootfs:
  source: ./rootfs
  format: erofs
cmd: ["/bin/sh", "/opt/pymonitor/start.sh"]
KRAFT

  echo "========== PREPARE COMPLETE =========="
  echo "Application: /opt/pymonitor"
  echo "Database: /app/pymonitor.db"
  echo "Port: $APP_PORT"
  ;;

build)
  login

  [[ -f "$BUILD_DIR/Kraftfile" ]] || {
    echo "ERROR: build files missing. Run prepare first."
    exit 1
  }

  echo "========== BUILD AND PUSH =========="

  "$CLI" build "$BUILD_DIR" \
    --output "$ORG/$NAME:latest"

  echo "Image pushed: $ORG/$NAME:latest"
  ;;

deploy)
  login

  echo "========== DEPLOY PYMONITOR =========="

  for R in $REGIONS; do
    R="$(printf '%s' "$R" | xargs)"
    [[ -n "$R" ]] || continue

    echo "========== REGION: $R =========="

    VOL="${NAME}-data-${R}"
    SERVICE="${NAME}-${R}"

    echo "Checking persistent volume: $VOL"

    if ! OUT="$("$CLI" volumes create \
      --name "$VOL" \
      --metro "$R" \
      --size "${VOLUME_MB}M" 2>&1)"; then

      if ! printf '%s' "$OUT" | grep -qiE \
        "already exists|in use|conflict"; then
        echo "ERROR: volume creation failed"
        echo "$OUT"
        exit 1
      fi

      echo "Existing volume will be reused."
    fi

    echo "Checking HTTPS service: $SERVICE"

    if ! OUT="$("$CLI" services create \
      --name "$SERVICE" \
      --metro "$R" \
      --services "443:${APP_PORT}/tls+http" \
      --services "80:443/http+redirect" 2>&1)"; then

      if ! printf '%s' "$OUT" | grep -qiE \
        "already exists|in use|conflict"; then
        echo "ERROR: service creation failed"
        echo "$OUT"
        exit 1
      fi

      echo "Existing service will be reused."
    fi

    echo "Removing old PyMonitor instance only..."

    for ID in $("$CLI" instances list -o json 2>/dev/null \
      | jq -r --arg n "$NAME" --arg r "$R" \
      '.[] | select(.name==$n and .metro==$r) | .uuid'); do

      "$CLI" instances delete "$ID" --force
    done

    sleep 3

    EXTRA_ENV=(
      -e "PORT=${APP_PORT}"
      -e "DATA_DIR=/app"
      -e "DB_PATH=/app/pymonitor.db"
      -e "CHECK_INTERVAL=${CHECK_INTERVAL:-60}"
      -e "REQUEST_TIMEOUT=${REQUEST_TIMEOUT:-12}"
    )

    if [[ -n "${PYMONITOR_SECRET_KEY:-}" ]]; then
      EXTRA_ENV+=(-e "SECRET_KEY=${PYMONITOR_SECRET_KEY}")
    fi

    if [[ -n "${PYMONITOR_ADMIN_USER:-}" ]]; then
      EXTRA_ENV+=(-e "ADMIN_USER=${PYMONITOR_ADMIN_USER}")
    fi

    if [[ -n "${PYMONITOR_ADMIN_PASSWORD:-}" ]]; then
      EXTRA_ENV+=(-e "ADMIN_PASSWORD=${PYMONITOR_ADMIN_PASSWORD}")
    fi

    if [[ -n "${TELEGRAM_BOT_TOKEN:-}" ]]; then
      EXTRA_ENV+=(-e "TELEGRAM_BOT_TOKEN=${TELEGRAM_BOT_TOKEN}")
    fi

    if [[ -n "${TELEGRAM_CHAT_ID:-}" ]]; then
      EXTRA_ENV+=(-e "TELEGRAM_CHAT_ID=${TELEGRAM_CHAT_ID}")
    fi

    echo "Starting PyMonitor instance..."

    OK=0
    for ATTEMPT in 1 2 3 4 5; do

      if OUT="$("$CLI" run \
        --metro "$R" \
        --name "$NAME" \
        --memory "${MEMORY_MB}M" \
        --service "$SERVICE" \
        --scale-to-zero policy=off \
        "${EXTRA_ENV[@]}" \
        -v "${VOL}:/app" \
        --image "$ORG/$NAME:latest" 2>&1)"; then

        echo "$OUT"
        OK=1
        break
      fi

      if printf '%s' "$OUT" | grep -qi "No image"; then
        echo "Image synchronization pending. Retry $ATTEMPT/5..."
        sleep 20
      else
        echo "ERROR: instance deployment failed"
        echo "$OUT"
        break
      fi
    done

    [[ "$OK" = 1 ]] || {
      echo "ERROR: deployment failed in region $R"
      exit 1
    }

  done

  echo "========== DEPLOYMENT RESULT =========="

  "$CLI" instances list -o json 2>/dev/null \
    | jq -r --arg n "$NAME" \
    '.[] | select(.name==$n) |
      "\(.metro) \(.state) https://\(.domains[0].fqdn // .fqdn // "?")"'

  echo "Database volume is preserved separately from the application image."
  ;;

*)
  echo "Unknown phase: $PHASE"
  exit 1
  ;;
esac
