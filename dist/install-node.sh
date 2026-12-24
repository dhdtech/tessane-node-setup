#!/usr/bin/env bash
set -euo pipefail

# Tessane Node bootstrap script for Debian 13+ (trixie or newer).
# Usage:
#   install-node.sh <enrollment-token>   install the daemon and enroll this machine
#   install-node.sh --repair             reinstall the daemon of an enrolled Node
#   Configure TESSANE_INSTALL_ASSET_BASE_URL or TESSANE_RELEASES_REPO from environment.

log() { printf '[tessane-node] %s\n' "$*"; }
die() { printf '[tessane-node] ERROR: %s\n' "$*" >&2; exit 1; }

RELEASES_REPO="${TESSANE_RELEASES_REPO:-}"
if [ -n "$RELEASES_REPO" ] && ! [[ "$RELEASES_REPO" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]; then
  die "TESSANE_RELEASES_REPO must look like owner/name"
fi
ASSET_BASE_URL="${TESSANE_INSTALL_ASSET_BASE_URL:-}"
if [ -z "$ASSET_BASE_URL" ]; then
  if [ -z "$RELEASES_REPO" ]; then
    die "TESSANE_RELEASES_REPO or TESSANE_INSTALL_ASSET_BASE_URL is required"
  fi
  ASSET_BASE_URL="https://github.com/${RELEASES_REPO}/releases/latest/download"
fi
ASSET_BASE_URL="${ASSET_BASE_URL%/}"
INSTALL_PATH="/usr/local/bin/tessane-node"
SERVICE_NAME="tessane-node"
SERVICE_PATH="/etc/systemd/system/tessane-node.service"
TESSANE_ETC_DIR="/etc/tessane"
RELEASE_ENV_PATH="${TESSANE_ETC_DIR}/release.env"

if [ "${EUID:-$(id -u)}" -ne 0 ]; then
  die "must be run as root (use sudo)"
fi

REPAIR=0
TOKEN="${1:-}"
if [ "$TOKEN" = "--repair" ]; then
  REPAIR=1
  TOKEN=""
  [ -s "${TESSANE_ETC_DIR}/credentials.json" ] || die "no enrolled Node on this machine; enroll it from Swarm"
  [ -n "$RELEASES_REPO" ] || die "TESSANE_RELEASES_REPO is required to repair a Node"
elif [ -z "$TOKEN" ]; then
  die "usage: install-node.sh <enrollment-token> | --repair"
fi

if [ ! -r /etc/os-release ]; then
  die "/etc/os-release not found; Debian 13 or newer is required"
fi

. /etc/os-release
OS_ID="${ID:-}"
OS_VERSION_ID="${VERSION_ID:-}"
OS_MAJOR="${OS_VERSION_ID%%.*}"
case "$OS_MAJOR" in
  ''|*[!0-9]*)
    die "cannot determine Debian version from VERSION_ID=${OS_VERSION_ID:-unknown}"
    ;;
esac
if [ "$OS_ID" != "debian" ] || [ "$OS_MAJOR" -lt 13 ]; then
  die "unsupported OS: ID=${OS_ID:-unknown} VERSION_ID=${OS_VERSION_ID:-unknown}. Debian 13 or newer is required"
fi
log "detected Debian ${OS_VERSION_ID}"

ARCH_RAW="$(uname -m)"
case "$ARCH_RAW" in
  x86_64|amd64) ARCH="amd64" ;;
  aarch64|arm64) ARCH="arm64" ;;
  *) die "unsupported architecture: ${ARCH_RAW} (need amd64 or arm64)" ;;
esac
log "detected architecture: ${ARCH}"

export DEBIAN_FRONTEND=noninteractive
missing_packages=()
for pkg in curl ca-certificates tmux; do
  if ! dpkg -s "$pkg" >/dev/null 2>&1; then
    missing_packages+=("$pkg")
  fi
done
if [ "${#missing_packages[@]}" -gt 0 ]; then
  log "installing base packages: ${missing_packages[*]}"
  apt-get update -y
  apt-get install -y --no-install-recommends "${missing_packages[@]}"
fi

command -v curl >/dev/null 2>&1 || die "curl is required"
command -v sha256sum >/dev/null 2>&1 || die "sha256sum is required"

TMPDIR="$(mktemp -d)"
cleanup() {
  rm -rf "$TMPDIR"
}
trap cleanup EXIT

ASSET_NAME="tessane-node-linux-${ARCH}"
ASSET_URL="${ASSET_BASE_URL}/${ASSET_NAME}"
SUMS_URL="${ASSET_BASE_URL}/sha256sums.txt"

log "downloading ${ASSET_NAME} and checksums"
curl -fsSL --retry 3 -o "${TMPDIR}/${ASSET_NAME}" "$ASSET_URL"
curl -fsSL --retry 3 -o "${TMPDIR}/sha256sums.txt" "$SUMS_URL"

EXPECTED_SHA="$(awk -v asset="$ASSET_NAME" '$2 == asset {print $1; exit}' "${TMPDIR}/sha256sums.txt")"
if [ -z "$EXPECTED_SHA" ]; then
  EXPECTED_SHA="$(awk -v asset="$ASSET_NAME" 'index($2, asset) {print $1; exit}' "${TMPDIR}/sha256sums.txt")"
fi
[ -n "$EXPECTED_SHA" ] || die "no checksum found for ${ASSET_NAME}"
ACTUAL_SHA="$(sha256sum "${TMPDIR}/${ASSET_NAME}" | awk '{print $1}')"
if [ "$EXPECTED_SHA" != "$ACTUAL_SHA" ]; then
  die "checksum verification failed for ${ASSET_NAME}"
fi
log "checksum verified"

install -m 0755 "${TMPDIR}/${ASSET_NAME}" "$INSTALL_PATH"

cat > "$SERVICE_PATH" <<'UNIT'
[Unit]
Description=Tessane Node daemon
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=root
EnvironmentFile=-/etc/tessane/release.env
ExecStart=/usr/local/bin/tessane-node run
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
UNIT
chmod 0644 "$SERVICE_PATH"
HAS_SYSTEMD=0
if [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1; then
  HAS_SYSTEMD=1
  systemctl daemon-reload
fi

mkdir -p "$TESSANE_ETC_DIR"
chmod 0700 "$TESSANE_ETC_DIR"

if [ -n "$RELEASES_REPO" ]; then
  printf 'TESSANE_RELEASE_REPO=%s\n' "$RELEASES_REPO" > "$RELEASE_ENV_PATH"
  chmod 0600 "$RELEASE_ENV_PATH"
  export TESSANE_RELEASE_REPO="$RELEASES_REPO"
else
  log "warning: TESSANE_RELEASES_REPO is not set; this Node cannot check for updates"
fi

if [ "$REPAIR" -eq 0 ]; then
  if [ -z "${TESSANE_API_URL:-}" ]; then
    die "TESSANE_API_URL is required"
  fi
  log "enrolling node against API ${TESSANE_API_URL}"
  "$INSTALL_PATH" enroll --token="$TOKEN"
fi
unset TOKEN

if [ "$HAS_SYSTEMD" -eq 1 ]; then
  log "starting ${SERVICE_NAME}"
  systemctl enable "$SERVICE_NAME" >/dev/null 2>&1 || true
  systemctl restart "$SERVICE_NAME"
  if ! systemctl is-active --quiet "$SERVICE_NAME"; then
    log "warning: ${SERVICE_NAME} is not active yet (check journalctl -u ${SERVICE_NAME})"
  fi
else
  if [ "$REPAIR" -eq 1 ]; then
    # /proc instead of pkill: slim images ship without procps.
    for exe in /proc/[0-9]*/exe; do
      case "$(readlink "$exe" 2>/dev/null || true)" in
        "$INSTALL_PATH"|"$INSTALL_PATH (deleted)")
          pid="${exe#/proc/}"
          kill "${pid%/exe}" 2>/dev/null || true
          ;;
      esac
    done
  fi
  log "systemd is not running; starting tessane-node in the background"
  nohup "$INSTALL_PATH" run >/dev/null 2>&1 &
fi

log "installation complete"
